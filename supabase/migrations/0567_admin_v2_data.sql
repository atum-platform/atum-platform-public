-- Mission Control v2. All collected rows contain metadata only.
begin;

-- Restore the actual predecessors on rollback, including full/held variants.
create table atum_private.admin_mc_v2_predecessors (definition text not null);
alter table atum_private.admin_mc_v2_predecessors enable row level security;
revoke all on atum_private.admin_mc_v2_predecessors from public, anon, authenticated, service_role, ledger_monitor;
insert into atum_private.admin_mc_v2_predecessors
select pg_get_functiondef(f) from unnest(array[
  'atum_private.admin_mc_last_active(uuid)'::regprocedure,
  'atum_private.admin_mc_failure_label(text)'::regprocedure,
  'atum_private.admin_people_facts(uuid[])'::regprocedure,
  'atum.admin_user_detail(uuid,integer,timestamptz,text)'::regprocedure,
  'atum.admin_mc_counts()'::regprocedure,
  'atum.admin_mc_people(text,text,text,jsonb,integer,jsonb)'::regprocedure,
  'atum.admin_mc_activity(timestamptz,integer)'::regprocedure,
  'atum.admin_mc_watchdog_scan(boolean)'::regprocedure
]) f;

create view atum_private.admin_mc_population as
select id, created_at from atum.principals
where kind = 'human' and state not in ('deleting', 'deleted');

create table atum_private.admin_mc_native_activity (
  person uuid not null references atum.principals(id) on delete cascade,
  kind text not null check (kind in ('send', 'answer', 'client')),
  evidence uuid not null,
  at timestamptz not null,
  surface text check (surface in ('mac', 'phone', 'work', 'web')),
  primary key (person, kind, evidence),
  check (kind = 'client' or surface is null)
);
create index admin_mc_native_activity_person_time
  on atum_private.admin_mc_native_activity(person, at desc);
create index admin_mc_native_activity_kind_time
  on atum_private.admin_mc_native_activity(kind, at desc, person);
create index admin_mc_native_activity_surface
  on atum_private.admin_mc_native_activity(person, at desc, evidence) where surface is not null;

create table atum_private.admin_mc_watermarks (
  source text primary key,
  observed_at timestamptz not null,
  through_at timestamptz not null,
  since_at timestamptz not null,
  stream_ordering bigint check (stream_ordering >= 0),
  check (since_at < through_at and through_at <= observed_at + interval '30 seconds')
);

create table atum_private.admin_mc_checks (
  checked_at timestamptz not null default statement_timestamp(),
  metric text not null,
  classification text not null check (classification in ('independent','consistency')),
  computed numeric not null,
  independent numeric not null,
  tolerance numeric not null check (tolerance >= 0),
  primary key (checked_at,metric)
);
create index admin_mc_checks_latest on atum_private.admin_mc_checks(metric,checked_at desc);

-- Limited to the verified identity and room relationships. This output contains
-- operational identity metadata, so only the trusted collector login can read it.
create function atum.admin_mc_synapse_scope() returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select jsonb_build_object(
    'people', coalesce((select jsonb_object_agg(h.matrix_user, h.principal)
      from atum_private.human_matrix_users h join atum_private.admin_mc_population p on p.id = h.principal), '{}'),
    'rooms', coalesce((select jsonb_agg(jsonb_build_array(r.room_id, h.matrix_user, m.matrix_user))
      from atum_private.canonical_rooms r
      join atum_private.human_matrix_users h on h.principal = r.owner
      join atum_private.admin_mc_population p on p.id = r.owner
      left join atum.matrix_agents m on m.principal = r.agent and m.owner = r.owner
      where r.app_id is not null or m.matrix_user is not null), '[]'),
    'through', w.through_at, 'streamOrdering', w.stream_ordering,
    'checkedAt', (select max(checked_at) from atum_private.admin_mc_checks where metric = 'Synapse answered turns'))
  from (values ('synapse')) s(source)
  left join atum_private.admin_mc_watermarks w using (source)
$$;

create function atum.admin_mc_collect_synapse(p_since timestamptz, p_through timestamptz, p_rows jsonb, p_stream bigint)
returns void language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if p_since is null or p_through is null or p_since >= p_through or p_through > statement_timestamp() + interval '30 seconds'
      or p_stream is null or p_stream < 0
      or p_since < p_through - interval '30 days' or jsonb_typeof(p_rows) is distinct from 'array'
      or jsonb_array_length(p_rows) > 100000 then
    raise exception 'invalid Synapse observation window';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.admin_mc_collect_synapse', 0));
  -- Serialize with the account deletion fence; cleanup cannot race a late replay.
  perform 1 from atum.principals p
  where p.kind='human' and p.state not in ('deleting','deleted') and p.id in (
    select r.person from jsonb_to_recordset(p_rows) as r(person uuid)
  )
  order by p.id for share of p;
  insert into atum_private.admin_mc_native_activity as a (person, kind, evidence, at, surface)
  select r.person, r.kind, r.evidence, r.at, r.surface
  from jsonb_to_recordset(p_rows) as r(person uuid, kind text, evidence uuid, at timestamptz, surface text)
  join atum_private.admin_mc_population p on p.id = r.person
  where r.at between p_through - interval '30 days' and p_through
  on conflict (person, kind, evidence) do update set at = excluded.at, surface = excluded.surface
  where case a.kind when 'client' then excluded.at > a.at else excluded.at < a.at end;
  insert into atum_private.admin_mc_watermarks as w
    values ('synapse', statement_timestamp(), p_through, p_since, p_stream)
  on conflict (source) do update set observed_at = excluded.observed_at, through_at = excluded.through_at,
    stream_ordering = excluded.stream_ordering,
    since_at = case when excluded.since_at <= w.through_at
      then least(w.since_at, excluded.since_at) else excluded.since_at end
  where excluded.through_at > w.through_at and excluded.stream_ordering >= w.stream_ordering;
  -- Keep per-person latest evidence for lifetime onboarding. Historical rows
  -- older than the replay interval need only the earliest answer and latest signal.
  delete from atum_private.admin_mc_native_activity a
  where a.at < p_through - interval '31 days'
    and exists (select from atum_private.admin_mc_native_activity b
      where b.person=a.person and b.kind=a.kind and b.surface is not distinct from a.surface and (
        b.at>a.at or (b.at=a.at and b.evidence>a.evidence)))
    and (a.kind<>'answer' or exists (select from atum_private.admin_mc_native_activity b
      where b.person=a.person and b.kind='answer' and (b.at,b.evidence)<(a.at,a.evidence)));
  delete from atum_private.admin_mc_native_activity a using atum.principals p
  where a.person = p.id and p.state in ('deleting', 'deleted');
end
$$;

-- Same UUID algorithm as native Hermes. The collector retains just this key.
create function atum_private.admin_mc_turn_key(p_room text, p_event text) returns uuid
language sql immutable strict set search_path = pg_catalog, pg_temp as $$
  select overlay(overlay(h placing '4' from 13 for 1)
    placing substr('89ab', ((get_byte(decode(h,'hex'),8) >> 4) & 3)+1, 1) from 17 for 1)::uuid
  from (select substr(encode(sha256(convert_to(p_room, 'UTF8') || decode('00','hex') || convert_to(p_event, 'UTF8')), 'hex'),1,32) h) digest
$$;

-- Direct legacy publication without a completion outcome has no trusted
-- publication time. Retain that evidence for "has answered" below, separately.
alter view atum_private.admin_mc_outcomes rename to admin_mc_legacy_outcomes;
create view atum_private.admin_mc_outcomes as
  select a.person, a.evidence as id, a.at, null::text as code, true as answered, null::uuid as app
  from atum_private.admin_mc_native_activity a where a.kind = 'answer'
  union all
  select l.* from atum_private.admin_mc_legacy_outcomes l
  where l.app is not null or l.code is not null
  union all
  select i.owner, i.fence, o.settled_at, null::text, true, null::uuid
  from atum.matrix_invocations i join atum_private.admin_mc_matrix_turns legacy on legacy.id = i.fence
  join atum_private.cloud_invocation_outcomes o on o.invocation = i.fence and o.outcome = 'answered'
  where i.published_event is not null and i.state = 'completed'
    and not exists (select 1 from atum_private.admin_mc_native_activity a
      where a.person = i.owner and a.kind = 'answer'
        and a.evidence = atum_private.admin_mc_turn_key(i.room, i.event));

create view atum_private.admin_mc_signals as
  select a.person, a.at, a.kind, a.surface, 'synapse'::text as source
  from atum_private.admin_mc_native_activity a where a.kind <> 'answer'
  union all
  select t.sender_principal, t.event_at, 'send', null::text, 'app_bot'
  from atum_private.app_bot_turns t
  where not exists (select from atum_private.admin_mc_native_activity a
    where a.person=t.sender_principal and a.kind='send'
      and a.evidence=atum_private.admin_mc_turn_key(t.room_id,t.event_id))
  union all
  select o.person, o.at, 'answer', null::text, 'delivery_receipt'
  from atum_private.admin_mc_outcomes o where o.answered;

create or replace function atum_private.admin_mc_last_active(p_person uuid) returns timestamptz
language sql stable set search_path = pg_catalog, pg_temp as $$
  select at from atum_private.admin_mc_signals
  where person = p_person and at <= now() order by at desc limit 1
$$;

create function atum_private.admin_mc_usage(p_from timestamptz, p_to timestamptz)
returns table (person uuid, paid numeric, promo numeric, earned numeric)
language sql stable set search_path = pg_catalog, pg_temp as $$
  select o.principal,
    -coalesce(sum(e.amount) filter (where e.account_id in (a.paid,a.held_paid)), 0),
    -coalesce(sum(e.amount) filter (where e.account_id in (a.promo,a.held_promo)), 0),
    -coalesce(sum(e.amount) filter (where e.account_id in (a.earned,a.held_earned)), 0)
  from ledger.operations o
  join ledger.principal_accounts a on a.principal = o.principal
  join ledger.pgledger_transfers tr on tr.metadata->>'operation' = o.id::text
  join ledger.pgledger_entries e on e.transfer_id = tr.id
    and e.account_id in (a.paid, a.earned, a.promo, a.held_paid, a.held_earned, a.held_promo)
  -- A usage reversal returns spend. A reversal of a top-up or grant is
  -- a funding adjustment, including Apple refunds recorded as reverse.
  cross join lateral (select case o.kind when 'reverse' then o.result->>'reversed_kind' else o.kind end as kind) u
  where o.created_at between p_from and p_to
    and (u.kind in ('settle_usage','cloud_admission_settle','settle_purchase','agent_hire','agent_hire_renewal')
      or left(u.kind,6) = 'usage_')
  group by o.principal
$$;

create function atum_private.admin_mc_protons(p_paid numeric, p_promo numeric, p_earned numeric)
returns jsonb language sql immutable set search_path = pg_catalog, pg_temp as $$
  select jsonb_build_object('paid', coalesce(p_paid,0)/1000000.0, 'promo', coalesce(p_promo,0)/1000000.0,
    'earned', coalesce(p_earned,0)/1000000.0, 'total',
    (coalesce(p_paid,0) + coalesce(p_promo,0) + coalesce(p_earned,0))/1000000.0)
$$;

create or replace function atum.admin_mc_counts() returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  with clock as (
    select date_trunc('day', now() at time zone 'Asia/Ho_Chi_Minh')
      at time zone 'Asia/Ho_Chi_Minh' as midnight
  ), recent as (
    select s.* from atum_private.admin_mc_signals s cross join clock c
    join atum_private.admin_mc_population p on p.id = s.person
    where s.kind = 'client' and s.at between least(c.midnight, now()-interval '5 minutes') and now()
  )
  select jsonb_build_object(
    'activeNow', (select count(distinct person) from recent where at >= now()-interval '5 minutes'),
    'activeToday', (select count(distinct person) from recent where at >= clock.midnight),
    'activeBySurface', (select coalesce(jsonb_object_agg(surface,n), '{}') from (
      select surface,count(distinct person) n from recent
      where surface is not null and at >= now()-interval '5 minutes' group by surface) s),
    'turnsToday', (select count(*) from atum_private.admin_mc_outcomes o
      join atum_private.admin_mc_population p on p.id = o.person where o.answered and o.at between midnight and now()),
    'failedToday', (select count(*) from atum_private.admin_mc_outcomes o
      join atum_private.admin_mc_population p on p.id = o.person where o.code is not null and o.at between midnight and now()),
    'newToday', (select count(*) from atum_private.admin_mc_population where created_at between midnight and now()),
    'paidToday', (select count(*) from atum_private.admin_mc_topups where paid_at between midnight and now()),
    'people', (select count(*) from atum_private.admin_mc_population),
    'protonsUsed7d', (select atum_private.admin_mc_protons(sum(paid),sum(promo),sum(earned))
      from atum_private.admin_mc_usage(now()-interval '7 days', now())),
    'generatedAt', now()
  ) from clock
$$;

-- Onboarding also recognizes historical published Matrix answers that lack
-- the settlement receipt required for the answered-turn total.
create view atum_private.admin_mc_onboarding_answers as
  select person, at from atum_private.admin_mc_outcomes where answered
  union all
  select person, created_at from atum_private.admin_mc_matrix_turns where published_event is not null;

create function atum_private.admin_mc_has_answer(p_person uuid) returns boolean
language sql stable set search_path = pg_catalog, pg_temp as $$
  select exists (select from atum_private.admin_mc_onboarding_answers a where a.person = p_person and a.at <= now())
$$;

create or replace function atum.admin_mc_people(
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
    from atum_private.admin_mc_population p
    left join atum_private.aliases a on a.principal = p.id and a.state = 'assigned'
    left join atum_private.principal_handle_names n on n.principal = p.id
    left join atum_private.google_connections g on g.owner = p.id
    cross join cfg
    where (
      cfg.search = '' or strpos(lower(coalesce(n.display_name, '')), lower(cfg.search)) > 0
      or strpos(lower(coalesce(a.handle, '')), lower(ltrim(cfg.search, '@'))) > 0 and ltrim(cfg.search, '@') <> ''
      or strpos(lower(coalesce(g.google_email, '')), lower(cfg.search)) > 0
      or exists (select 1 from atum.principal_identities i where i.principal = p.id
        and i.issuer = p_mas_search->>'issuer' and (p_mas_search->'subjects') ? i.subject)
    )
  ), starts_today as not materialized (
    select o.person from atum_private.admin_mc_outcomes o cross join cfg
    where o.answered and o.at between cfg.midnight and now()
  ), active_now as (
    select distinct s.person from atum_private.admin_mc_signals s
    where s.at between now() - interval '5 minutes' and now()
  ), recent_failures as (
    select distinct o.person from atum_private.admin_mc_outcomes o
    where o.code is not null and o.at between now() - interval '24 hours' and now()
  ), balances as (
    select a.principal, coalesce(sum(b.balance), 0) as balance
    from ledger.principal_accounts a join people p on p.id = a.principal
    join ledger.pgledger_accounts b on b.id in (a.paid, a.earned, a.promo)
    group by a.principal
  ), spend as (
    select u.*, u.paid + u.promo + u.earned as amount
    from atum_private.admin_mc_usage(now() - interval '7 days', now()) u join people p on p.id = u.person
  ), paid as (
    select distinct buyer from atum_private.admin_mc_topups where paid_at <= now() and buyer is not null
  ), rows as (
    select p.*,
           a.person is not null as active,
           p.joined between cfg.midnight and now() as new_today,
           f.person is not null as failing,
           paid.buyer is not null or coalesce(s.amount, 0) > 0 as spent,
           coalesce(b.balance, 0) as balance, coalesce(s.amount, 0) as spent_7d,
           atum_private.admin_mc_protons(s.paid,s.promo,s.earned) as used_7d,
           paid.buyer is not null as topped_up,
           case when p.joined <= now() - interval '24 hours'
             then p.handle is null or not atum_private.admin_mc_has_answer(p.id)
             else false end as stuck
    from people p cross join cfg
    left join active_now a on a.person = p.id
    left join recent_failures f on f.person = p.id
    left join balances b on b.principal = p.id
    left join spend s on s.person = p.id
    left join paid on paid.buyer = p.id
  ), filters as (
    select count(*) as total, count(*) filter (where active) as active,
           count(*) filter (where new_today) as new_today, count(*) filter (where stuck) as stuck,
           count(*) filter (where failing) as failing, count(*) filter (where spent) as spent,
           count(*) filter (where topped_up) as paid_topup, count(*) filter (where spent_7d > 0) as used_protons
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
      when 'stuck' then stuck when 'failing' then failing when 'spent_money' then spent
      when 'paid_topup' then topped_up when 'used_protons' then spent_7d > 0 else true end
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
           f.at as failure_at, f.code, client.surface, client.at as surface_at, client.source as surface_source,
           case when p.handle is null then 'signed_up'
                when (case when p.joined <= now() - interval '24 hours' then p.stuck
                      else not atum_private.admin_mc_has_answer(p.id) end) then 'handle'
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
    left join lateral (
      select a.surface, a.at, a.source from atum_private.admin_mc_signals a
      where a.person = p.id and a.surface is not null and a.at <= now()
      order by a.at desc, a.surface, a.source limit 1
    ) client on true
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
      'joinedAt', p.joined, 'lastActiveAt', p.last_active, 'activeNow', p.active, 'surface', p.surface,
      'surfaceAt', p.surface_at, 'surfaceSource', p.surface_source,
      'turnsToday', p.today, 'lastFailure', case when p.code is not null then jsonb_build_object(
        'at', p.failure_at, 'code', p.code, 'label', atum_private.admin_mc_failure_label(p.code)) end,
      'protons', jsonb_build_object('balance', p.balance / 1000000.0, 'spent7d', p.spent_7d / 1000000.0, 'used7d', p.used_7d),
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
      'stuck', stuck, 'failing', failing, 'spent_money', spent, 'paid_topup', paid_topup, 'used_protons', used_protons) from filters),
    'nextCursor', case when (select count(*) from page_plus) > (select page_size from cfg) then (
      select (jsonb_build_object('value', sort_value::text, 'id', id, 'sort', p_sort)
        || case when p_sort = 'name' then jsonb_build_object('sort_name', sort_name) else '{}'::jsonb end)::text
      from page order by sort_value desc, sort_name desc, id desc limit 1) end
  )
$$;

create or replace function atum.admin_mc_activity(p_since timestamptz default null, p_limit integer default 50) returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  with window_start as not materialized (
    select greatest(now() - interval '30 days', coalesce(p_since, now() - interval '7 days')) as since
  ), recent_first_answers as (
    select o.person, min(o.at) as at
    from atum_private.admin_mc_onboarding_answers o cross join window_start w
    where o.person is not null and o.at between w.since and now()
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
    where not exists (select from atum_private.admin_mc_onboarding_answers o
      where o.person = a.person and o.at < w.since)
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
      and (e.person is null or exists (select 1 from atum_private.admin_mc_population p where p.id = e.person))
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

create or replace function atum.admin_mc_watchdog_scan(p_seed boolean default false) returns integer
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
      and (a.handle is null or not atum_private.admin_mc_has_answer(p.id))
  ), candidates as materialized (
    select 'turn_failures:' || p.id as key, 'turn_failures' as kind, 'P2' as level,
           'Turn failure burst' as title, count(*) || ' failed turns in 30 minutes · App + legacy failures · native not measured' as detail, p.id as person
    from atum_private.admin_mc_outcomes t join atum_private.admin_mc_population p on t.person = p.id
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
    where i.closed_at is null and (
      (i.kind <> 'dashboard_mismatch' and not exists (select 1 from candidates c where c.key = i.dedupe_key))
      or (i.kind = 'dashboard_mismatch' and not exists (
        select from atum_private.admin_mc_checks c
        where c.metric = substr(i.dedupe_key, length('dashboard_mismatch:') + 1)
          and c.checked_at >= scan_at - interval '15 minutes'
      ))
    )
  )
  select count(*) into open_count from candidates;
  delete from atum_private.admin_incidents where closed_at < scan_at - interval '30 days';
  insert into atum_private.admin_mc_watermarks(source,observed_at,through_at,since_at) values ('watchdog',scan_at,scan_at,scan_at-interval '1 second')
  on conflict (source) do update set observed_at=excluded.observed_at,through_at=excluded.through_at;
  return open_count;
end
$$;

create table atum_private.admin_mc_download_hours (
  hour timestamptz not null,
  path text not null check (path ~ '^/[A-Za-z0-9_./+-]+[.]dmg$'),
  version text not null check (version ~ '^[0-9]{1,6}[.][0-9]{1,6}[.][0-9]{1,6}$'),
  status integer not null check (status in (200,206)),
  requests bigint not null check (requests >= 0),
  sample_interval numeric not null check (sample_interval >= 1),
  primary key (hour, path, status)
);

create table atum_private.admin_mc_crash_free (
  version text primary key check (version ~ '^[0-9]{1,6}[.][0-9]{1,6}[.][0-9]{1,6}$'),
  sessions bigint not null check (sessions > 0),
  rate numeric not null check (rate between 0 and 1)
);

create table atum_private.admin_mc_installations (
  person uuid not null references atum.principals(id) on delete cascade,
  installation uuid not null,
  platform text not null check (platform = 'mac'),
  channel text not null check (channel in ('stable','beta')),
  arch text not null check (arch in ('arm64','x64')),
  first_at timestamptz not null,
  first_version text not null,
  first_launch boolean not null,
  last_at timestamptz not null,
  version text not null,
  primary key (person, installation)
);
create index admin_mc_installations_last on atum_private.admin_mc_installations(last_at desc);

create table atum_private.admin_mc_installation_days (
  person uuid not null,
  installation uuid not null,
  day date not null,
  observed_at timestamptz not null,
  version text not null,
  primary key (day, person, installation),
  foreign key (person, installation)
    references atum_private.admin_mc_installations(person, installation) on delete cascade
);

-- The authenticated app transport must resolve the principal before using this
-- server-only seam. Installation ID is a random app install ID, never a relay ID.
create table atum_private.admin_mc_installation_versions (
  person uuid not null,
  installation uuid not null,
  version text not null,
  first_at timestamptz not null,
  primary key (person,installation,version),
  foreign key (person,installation)
    references atum_private.admin_mc_installations(person,installation) on delete cascade
);
alter table atum_private.admin_mc_installation_versions enable row level security;
revoke all on atum_private.admin_mc_installation_versions from public,anon,authenticated,service_role,ledger_monitor;

create function atum.admin_mc_observe_installation(
  p_person uuid, p_installation uuid, p_channel text, p_arch text, p_version text,
  p_first_launch boolean default null
) returns void language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare stamp timestamptz := statement_timestamp();
begin
  if p_version is null or p_version !~ '^[0-9]{1,6}[.][0-9]{1,6}[.][0-9]{1,6}$' then
    raise exception 'invalid installation version';
  end if;
  perform 1 from atum.principals where id = p_person and kind = 'human' and state = 'active' for share;
  if not found then raise exception 'installation owner unavailable'; end if;
  -- Null is an observation from a client without first-launch instrumentation.
  -- Keep the first telemetry boundary even if the originating account is erased.
  if p_first_launch is not null then
    insert into atum_private.admin_mc_watermarks as w(source,observed_at,through_at,since_at)
      values ('first_launch', stamp, stamp, stamp - interval '1 microsecond')
    on conflict (source) do update set observed_at = greatest(w.observed_at, excluded.observed_at),
      through_at = least(w.through_at, excluded.through_at), since_at = least(w.since_at, excluded.since_at);
  end if;
  insert into atum_private.admin_mc_installations as i
    values (p_person,p_installation,'mac',p_channel,p_arch,stamp,p_version,p_first_launch is true,stamp,p_version)
  on conflict (person,installation) do update set
    first_at = least(i.first_at, excluded.first_at),
    first_version = case when excluded.first_at < i.first_at then excluded.first_version else i.first_version end,
    first_launch = case when excluded.first_at < i.first_at then excluded.first_launch else i.first_launch end,
    last_at = greatest(i.last_at, excluded.last_at),
    version = case when excluded.last_at >= i.last_at then excluded.version else i.version end,
    channel = case when excluded.last_at >= i.last_at then excluded.channel else i.channel end,
    arch = case when excluded.last_at >= i.last_at then excluded.arch else i.arch end;
  insert into atum_private.admin_mc_installation_versions as v values (p_person,p_installation,p_version,stamp)
  on conflict (person,installation,version) do update set first_at = least(v.first_at,excluded.first_at);
  insert into atum_private.admin_mc_installation_days as d
    values (p_person,p_installation,(stamp at time zone 'Asia/Ho_Chi_Minh')::date,stamp,p_version)
  on conflict (day,person,installation) do update set observed_at = stamp,version = p_version
  where stamp >= d.observed_at;
end
$$;

create table atum_private.admin_mc_release_manifest (
  singleton boolean primary key default true check (singleton),
  version text not null check (version ~ '^[0-9]{1,6}[.][0-9]{1,6}[.][0-9]{1,6}$')
);

create function atum.admin_mc_collect_releases(
  p_since timestamptz, p_through timestamptz, p_version text, p_rows jsonb
) returns void language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if p_since is null or p_through is null or p_since >= p_through or p_through > statement_timestamp()
      or p_since < p_through - interval '30 days'
      or p_since <> date_bin(interval '1 hour',p_since,'2000-01-01Z'::timestamptz)
      or p_through <> date_bin(interval '1 hour',p_through,'2000-01-01Z'::timestamptz)
      or jsonb_typeof(p_rows) is distinct from 'array' or jsonb_array_length(p_rows) >= 10000 then
    raise exception 'invalid edge observation window';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.admin_mc_collect_releases', 0));
  if exists(select 1 from atum_private.admin_mc_watermarks where source = 'cloudflare'
    and (through_at > p_through or (through_at = p_through and since_at <= p_since))) then return; end if;
  delete from atum_private.admin_mc_download_hours where hour >= p_since and hour < p_through;
  insert into atum_private.admin_mc_download_hours
  select r.* from jsonb_to_recordset(p_rows) as r(hour timestamptz,path text,version text,
    status integer,requests bigint,sample_interval numeric)
  where r.hour >= p_since and r.hour < p_through;
  insert into atum_private.admin_mc_release_manifest (version) values (p_version)
  on conflict (singleton) do update set version = excluded.version;
  insert into atum_private.admin_mc_watermarks as w(source,observed_at,through_at,since_at) values ('cloudflare',statement_timestamp(),p_through,p_since)
  on conflict (source) do update set observed_at = excluded.observed_at, through_at = excluded.through_at,
    since_at = case when excluded.since_at <= w.through_at
      then least(w.since_at,excluded.since_at) else excluded.since_at end;
  delete from atum_private.admin_mc_download_hours where hour < p_through - interval '35 days';
end
$$;

create function atum.admin_mc_collect_crash_free(p_since timestamptz, p_through timestamptz, p_rows jsonb)
returns void language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if p_since is null or p_through is null or p_through > statement_timestamp()
      or p_since <> p_through - interval '7 days'
      or jsonb_typeof(p_rows) is distinct from 'array' or jsonb_array_length(p_rows) > 200 then
    raise exception 'invalid release health observation window';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.admin_mc_collect_crash_free', 0));
  if exists(select 1 from atum_private.admin_mc_watermarks where source = 'sentry' and through_at >= p_through) then return; end if;
  delete from atum_private.admin_mc_crash_free;
  insert into atum_private.admin_mc_crash_free
  select * from jsonb_to_recordset(p_rows) as r(version text,sessions bigint,rate numeric);
  insert into atum_private.admin_mc_watermarks(source,observed_at,through_at,since_at) values ('sentry',statement_timestamp(),p_through,p_since)
  on conflict (source) do update set observed_at = excluded.observed_at,through_at = excluded.through_at,since_at = excluded.since_at;
end
$$;

create function atum_private.admin_mc_source(p_source text, p_label text, p_max_age interval) returns jsonb
language sql stable set search_path = pg_catalog, pg_temp as $$
  select jsonb_build_object('source',p_label,'asOf',least(w.through_at, w.observed_at),'coverageSince',w.since_at,'status',
    case when w.through_at is null then 'unavailable'
         when now() - w.through_at > p_max_age then 'stale' else 'fresh' end)
  from (values(p_source)) s(key) left join atum_private.admin_mc_watermarks w on w.source = s.key
$$;

create function atum.admin_mc_freshness() returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select jsonb_build_object(
    'counts', atum_private.admin_mc_source('synapse','Synapse, Atum receipts, people and wallet ledger',interval '3 minutes'),
    'people', atum_private.admin_mc_source('synapse','Synapse, Atum receipts, people and wallet ledger',interval '3 minutes'),
    'activity', atum_private.admin_mc_source('synapse','Synapse and Atum activity receipts',interval '3 minutes'),
    'incidents', atum_private.admin_mc_source('watchdog','Atum watchdog',interval '10 minutes'),
    'releases', atum_private.admin_mc_source('cloudflare','Cloudflare edge request analytics',interval '3 hours'))
$$;

create function atum.admin_mc_topups_ict(p_days integer) returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  with days as (
    select (now() at time zone 'Asia/Ho_Chi_Minh')::date - g.offset_days as day
    from generate_series(0, greatest(0,least(coalesce(p_days,30),90)-1)) g(offset_days)
  ), orders as (
    select paid_at,amount_vnd from atum_private.matrix_proton_topup_orders
    union all
    select paid_at,amount_vnd from atum_private.proton_orders
  )
  select jsonb_build_object('asOf',now(),'days',jsonb_agg(to_jsonb(paid) order by day))
  from (
    select d.day,count(o.paid_at) as paid_orders,coalesce(sum(o.amount_vnd),0) as paid_vnd
    from days d left join orders o
      on o.paid_at >= (d.day::timestamp at time zone 'Asia/Ho_Chi_Minh')
      and o.paid_at < ((d.day+1)::timestamp at time zone 'Asia/Ho_Chi_Minh')
      and o.paid_at <= now()
    group by d.day
  ) paid
$$;

create function atum.admin_mc_release_snapshot() returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  with coverage as (
    select through_at as edge_to, greatest(since_at, through_at - interval '30 days') as edge_from,
      since_at <= through_at - interval '7 days' as seven_days,
      since_at <= through_at - interval '14 days' as fourteen_days
    from atum_private.admin_mc_watermarks where source = 'cloudflare'
  ), installs as (
    select distinct on (i.installation) i.*,
      min(i.first_at) over (partition by i.installation) as cohort_first_at,
      first_value(i.first_version) over first_observation as cohort_first_version,
      first_value(i.first_launch) over first_observation as cohort_first_launch
    from atum_private.admin_mc_installations i
    join atum_private.admin_mc_population p on p.id = i.person
    window first_observation as (partition by i.installation order by i.first_at,i.person)
    order by i.installation,i.last_at desc,i.person
  ), first_launch_telemetry as (
    select through_at as started_at from atum_private.admin_mc_watermarks where source = 'first_launch'
  ), launches as (
    select i.* from installs i cross join first_launch_telemetry t
    where i.cohort_first_launch and i.cohort_first_at between t.started_at and statement_timestamp()
  ), observed as (
    select min(cohort_first_at) as since_at,max(last_at) as through_at from installs
  ), active as (
    select * from installs where last_at between statement_timestamp() - interval '7 days' and statement_timestamp()
  ), first_launches as (
    select * from launches where cohort_first_at between statement_timestamp() - interval '7 days' and statement_timestamp()
  ), edge as (
    select d.* from atum_private.admin_mc_download_hours d cross join coverage w
    where d.hour >= w.edge_to - interval '7 days' and d.hour < w.edge_to
  ), release_versions as (
    select version from edge union select version from active union select cohort_first_version from first_launches
    union select version from atum_private.admin_mc_crash_free union select version from atum_private.admin_mc_release_manifest
  ), daily_edge as (
    select (d.hour at time zone 'Asia/Ho_Chi_Minh')::date as day,
      coalesce(sum(d.requests) filter (where d.status = 200),0) fetches,
      coalesce(sum(d.requests) filter (where d.status = 206),0) ranges,
      bool_or(d.sample_interval > 1) estimated
    from atum_private.admin_mc_download_hours d cross join coverage w
    where d.hour >= w.edge_from and d.hour < w.edge_to group by 1
  ), daily_installs as (
    select (cohort_first_at at time zone 'Asia/Ho_Chi_Minh')::date as day,count(*) n
    from launches where cohort_first_at >= now() - interval '30 days' group by 1
  ), active_days as (
    select d.day,d.version,count(*) n from (
      select distinct on (d.day,d.installation) d.*
      from atum_private.admin_mc_installation_days d
      join atum_private.admin_mc_population p on p.id=d.person
      order by d.day,d.installation,d.observed_at desc,d.person
    ) d
    where d.day >= (now() at time zone 'Asia/Ho_Chi_Minh')::date-13 group by 1,2
  ), adoption as (
    select r.version, count(*) filter (where string_to_array(a.version,'.')::int[] >= string_to_array(r.version,'.')::int[]) n,
      count(*) eligible from atum_private.admin_mc_release_manifest r cross join active a
    where a.channel = 'stable' and a.arch = 'arm64' group by r.version
  )
  select jsonb_build_object(
    'dmgFetches7d',case when (select seven_days from coverage)
      then (select coalesce(sum(requests),0) from edge where status = 200) end,
    'dmgFetchesPrevious7d',case when (select fourteen_days from coverage) then (
      select coalesce(sum(d.requests),0) from atum_private.admin_mc_download_hours d cross join coverage w
      where d.hour >= w.edge_to - interval '14 days' and d.hour < w.edge_to - interval '7 days'
        and d.status = 200
    ) end,
    'dmgRangeRequests7d',case when (select seven_days from coverage)
      then (select coalesce(sum(requests),0) from edge where status = 206) end,
    'latestStableVersion',(select version from atum_private.admin_mc_release_manifest),
    'firstLaunches7d',case when exists (select from first_launch_telemetry) then (select count(*) from first_launches) end,
    'firstLaunchesPrevious7d',case when (select started_at from first_launch_telemetry) <= statement_timestamp() - interval '14 days' then (
      select count(*) from launches
      where cohort_first_at >= statement_timestamp() - interval '14 days'
        and cohort_first_at < statement_timestamp() - interval '7 days'
    ) end,
    'activeInstalls7d',case when observed.since_at is not null then (select count(*) from active) end,
    'adoption',(select jsonb_build_object('version',version,'count',n,'eligible',eligible) from adoption),
    'dailyFetches',coalesce((select jsonb_agg(jsonb_build_object('day',day,'fetches',fetches,
      'rangeRequests',ranges,'estimated',estimated) order by day) from daily_edge),'[]'),
    'dailyFirstLaunches',coalesce((select jsonb_agg(jsonb_build_object('day',day,'count',n) order by day) from daily_installs),'[]'),
    'dailyActiveInstalls',coalesce((select jsonb_agg(jsonb_build_object('day',day,'version',version,'count',n)
      order by day,version) from active_days),'[]'),
    'versions',coalesce((select jsonb_agg(jsonb_build_object('version',v.version,'platform','mac',
      'dmgFetches7d', case when (select seven_days from coverage)
        then (select coalesce(sum(d.requests),0) from edge d where d.version = v.version and status = 200) end,
      'firstLaunches7d',case when exists (select from first_launch_telemetry) then (select count(*) from first_launches i where i.cohort_first_version = v.version) end,
      'activeInstalls7d',case when observed.since_at is not null then (select count(*) from active i where i.version = v.version) end,
      'crashFreeSessionRate',s.rate) order by string_to_array(v.version,'.')::int[] desc)
      from release_versions v left join atum_private.admin_mc_crash_free s using(version)), '[]'),
    'freshness',jsonb_build_object(
      'downloads',atum_private.admin_mc_source('cloudflare','Cloudflare edge request analytics',interval '3 hours'),
      'crashFree',atum_private.admin_mc_source('sentry','Sentry release health sessions',interval '3 hours'),
      'firstLaunches',jsonb_build_object('source','Authenticated Mac first-launch flags',
        'asOf',(select observed_at from atum_private.admin_mc_watermarks where source='first_launch'),
        'coverageSince',(select started_at from first_launch_telemetry),'status',case
        when not exists(select from first_launch_telemetry) then 'unavailable'
        when now()-(select observed_at from atum_private.admin_mc_watermarks where source='first_launch') > interval '1 day' then 'stale' else 'fresh' end),
      'installations',jsonb_build_object('source','Authenticated Mac first-launch and version observations',
        'asOf',observed.through_at,'coverageSince',observed.since_at,'status',case
        when observed.through_at is null then 'unavailable'
        when now()-observed.through_at > interval '1 day' then 'stale' else 'fresh' end))
  ) from observed
$$;
alter table atum_private.admin_incidents drop constraint admin_incidents_kind_check;
alter table atum_private.admin_incidents add constraint admin_incidents_kind_check
  check (kind in ('turn_failures','signup_stall','app_failure_rate','topup_not_credited',
                  'assistant_crashloop','dashboard_mismatch'));

create function atum.admin_mc_reconciliation_snapshot() returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  with latest as (
    select distinct on (metric) metric, checked_at, classification, computed, independent, tolerance
    from atum_private.admin_mc_checks
    where checked_at >= statement_timestamp() - interval '30 days'
    order by metric, checked_at desc
  )
  select jsonb_build_object(
    'checkedAt', max(checked_at),
    'metrics', jsonb_agg(jsonb_build_object(
      'name', metric, 'checkedAt', checked_at, 'computed', computed, 'independent', independent, 'classification', classification,
      'tolerance', tolerance, 'ok', abs(computed-independent) <= tolerance
    ) order by metric)
  )
  from latest having count(*) > 0
$$;

create function atum_private.admin_mc_record_check(
  p_metric text, p_computed numeric, p_independent numeric,
  p_classification text default 'consistency', p_tolerance numeric default 0
) returns void language plpgsql set search_path = pg_catalog, pg_temp as $$
declare stamp timestamptz := statement_timestamp();
begin
  perform pg_advisory_xact_lock(hashtextextended('atum.admin_mc_watchdog', 0));
  insert into atum_private.admin_mc_checks values (stamp,p_metric,p_classification,p_computed,p_independent,p_tolerance);
  if abs(p_computed-p_independent) > p_tolerance then
    -- External append-only sources can settle between reads. Require two
    -- consecutive fresh mismatches before paging on these metrics.
    if p_metric in ('DMG fetches','Synapse active people','Synapse answered turns','Linked Matrix users')
       and not coalesce((select abs(computed-independent) > tolerance
         from atum_private.admin_mc_checks where metric=p_metric
           and checked_at between stamp - interval '15 minutes' and stamp and checked_at < stamp
         order by checked_at desc limit 1), false) then
      return;
    end if;
    insert into atum_private.admin_incidents as i (dedupe_key,kind,level,title,detail,opened_at)
      values ('dashboard_mismatch:' || p_metric,'dashboard_mismatch','P2',
        'Dashboard data mismatch: ' || p_metric,
        format('Dashboard %s, source %s, tolerance %s',p_computed,p_independent,p_tolerance),stamp)
    on conflict (dedupe_key) do update set
      id = case when i.closed_at is not null then excluded.id else i.id end,
      opened_at = case when i.closed_at is not null then stamp else i.opened_at end,
      notified_at = case when i.closed_at is not null then null else i.notified_at end,
      cooldown_until = case when i.closed_at is not null then null else i.cooldown_until end,
      closed_at = null,detail = excluded.detail;
  else
    update atum_private.admin_incidents set closed_at = stamp
    where dedupe_key = 'dashboard_mismatch:' || p_metric and closed_at is null;
  end if;
end
$$;

create function atum.admin_mc_reconcile()
returns void language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  snapshot jsonb;
  releases jsonb;
  midnight timestamptz := date_trunc('day', now() at time zone 'Asia/Ho_Chi_Minh') at time zone 'Asia/Ho_Chi_Minh';
  metric record;
begin
  if current_setting('transaction_isolation') not in ('repeatable read','serializable') then
    raise exception 'Mission Control reconciliation requires a repeatable snapshot' using errcode = '25000';
  end if;
  snapshot := atum.admin_mc_counts();
  releases := atum.admin_mc_release_snapshot();
  for metric in
    select * from (values
      ('people', (select count(*) from atum.principals p where p.kind='human' and p.state not in ('deleting','deleted'))),
      ('newToday', (select count(*) from atum.principals p where p.kind='human'
        and p.state not in ('deleting','deleted') and p.created_at between midnight and now())),
      ('paidToday', (select count(*) from (
        select paid_at from atum_private.matrix_proton_topup_orders
        union all select paid_at from atum_private.proton_orders) o where o.paid_at between midnight and now())),
      ('failedToday', (select count(*) from (
          select i.person from atum_private.cloud_invocation_outcomes o
          join atum_private.admin_mc_matrix_turns i on i.id=o.invocation
          where o.outcome in ('failed','uncertain') and o.settled_at between midnight and now()
          union all
          select t.sender_principal from atum_private.app_bot_turns t
          where (t.state in ('failed','undeliverable') or t.outcome_code in ('app_timeout','outcome_unknown','app_unavailable'))
            and t.updated_at between midnight and now()
        ) f join atum.principals p on p.id=f.person and p.kind='human' and p.state not in ('deleting','deleted'))),
      ('activeNow', (select count(distinct a.person) from atum_private.admin_mc_native_activity a
        join atum_private.admin_mc_population p on p.id=a.person
        where a.kind='client' and a.at between now()-interval '5 minutes' and now())),
      ('activeToday', (select count(distinct a.person) from atum_private.admin_mc_native_activity a
        join atum_private.admin_mc_population p on p.id=a.person
        where a.kind='client' and a.at between midnight and now()))
    ) m(key,value)
  loop
    perform atum_private.admin_mc_record_check(metric.key,(snapshot->>metric.key)::numeric,metric.value);
  end loop;
  perform atum_private.admin_mc_record_check('turnsToday',(snapshot->>'turnsToday')::numeric,
    (select count(*) from (
      select a.person from atum_private.admin_mc_native_activity a
      where a.kind='answer' and a.at between midnight and now()
      union all
      select t.sender_principal from atum_private.app_bot_turns t
      where t.state='published' and t.outcome_code='reply'
        and coalesce(t.published_at,t.updated_at) between midnight and now()
      union all
      select i.owner from atum_private.cloud_invocation_outcomes o
      join atum.matrix_invocations i on i.fence=o.invocation
      where o.outcome='answered' and o.settled_at between midnight and now()
        and i.published_event is not null and i.state='completed' and i.group_mode is null
        and coalesce(i.group_depth,0)=0 and i.cloud_group_invocation is null and i.task_id is null
        and i.event not like '$atum-%' and not exists (select from atum_private.admin_mc_native_activity a
          where a.person=i.owner and a.kind='answer' and a.evidence=atum_private.admin_mc_turn_key(i.room,i.event))
    ) deliveries join atum_private.admin_mc_population p on p.id=deliveries.person));
  -- Reverse the relation used by the dashboard: collect account activity
  -- from signed entries first, then select matching usage operations.
  perform atum_private.admin_mc_record_check('Protons used 7d',
    (snapshot#>>'{protonsUsed7d,total}')::numeric,
    (select -coalesce(sum(e.amount),0)/1000000.0 from ledger.pgledger_entries e
      join ledger.pgledger_transfers t on t.id=e.transfer_id
      where exists (select from ledger.principal_accounts a join ledger.operations o on o.principal=a.principal
        cross join lateral (select coalesce(case when o.kind='reverse' then o.result->>'reversed_kind' end,
          o.kind) as kind) u
        where e.account_id in (a.paid,a.promo,a.earned,a.held_paid,a.held_promo,a.held_earned)
          and o.id::text=t.metadata->>'operation' and o.created_at between now()-interval '7 days' and now()
          and (u.kind in ('settle_usage','cloud_admission_settle','settle_purchase','agent_hire','agent_hire_renewal')
            or u.kind like 'usage\_%'))));
  -- Independently test the balance cache against every wallet's signed entries.
  -- A stock balance alone cannot reconcile a 7d flow with unrelated credits.
  perform atum_private.admin_mc_record_check('wallet balance',
    (select coalesce(sum(b.balance),0) from ledger.pgledger_accounts b where exists (
      select from ledger.principal_accounts a where b.id in (a.paid,a.promo,a.earned))),
    (select coalesce(sum(e.amount),0) from ledger.pgledger_entries e where exists (
      select from ledger.principal_accounts a where e.account_id in (a.paid,a.promo,a.earned))), 'independent');
  if releases->>'firstLaunches7d' is not null then
    perform atum_private.admin_mc_record_check('first launches 7d',(releases->>'firstLaunches7d')::numeric,
      (select count(*) from (
        select distinct on (i.installation) i.first_at,i.first_launch
        from atum_private.admin_mc_installations i
        join atum_private.admin_mc_population p on p.id=i.person
        order by i.installation,i.first_at,i.person
      ) first_seen where first_launch and first_at between statement_timestamp()-interval '7 days' and statement_timestamp()
        and first_at >= (select through_at from atum_private.admin_mc_watermarks where source='first_launch')));
  end if;
  if releases->>'activeInstalls7d' is not null then
    perform atum_private.admin_mc_record_check('active installs 7d',(releases->>'activeInstalls7d')::numeric,
      (select count(distinct d.installation) from atum_private.admin_mc_installation_days d
        join atum_private.admin_mc_population p on p.id=d.person
        where d.day >= (statement_timestamp() at time zone 'Asia/Ho_Chi_Minh')::date - 7
          and d.observed_at between statement_timestamp()-interval '7 days' and statement_timestamp()));
  end if;
  if releases#>>'{adoption,eligible}' is not null then
    for metric in
      select count(*) as eligible,
        count(*) filter(where string_to_array(d.version,'.')::int[] >=
          string_to_array(releases#>>'{adoption,version}','.')::int[]) as current_version
      from (
        select distinct on (day.installation) day.installation, day.version, i.arch,i.channel
        from atum_private.admin_mc_installation_days day
        join atum_private.admin_mc_installations i using(person,installation)
        join atum_private.admin_mc_population p on p.id=day.person
        where day.day >= (statement_timestamp() at time zone 'Asia/Ho_Chi_Minh')::date - 7
          and day.observed_at between statement_timestamp()-interval '7 days' and statement_timestamp()
        order by day.installation,day.observed_at desc,day.person
      ) d where d.channel='stable' and d.arch='arm64'
    loop
      perform atum_private.admin_mc_record_check('update adoption numerator',
        (releases#>>'{adoption,count}')::numeric,metric.current_version);
      perform atum_private.admin_mc_record_check('update adoption eligible',
        (releases#>>'{adoption,eligible}')::numeric,metric.eligible);
    end loop;
  end if;
  delete from atum_private.admin_mc_checks where checked_at < now()-interval '30 days';
end
$$;

-- Requery with dimensions omitted (the monitor uses longer, closed windows
-- for this check so normal edge late-arrival and sampling have settled).
create function atum.admin_mc_reconcile_downloads(p_from timestamptz,p_to timestamptz,p_expected bigint,p_sampled boolean)
returns void language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare actual numeric; sampled boolean;
begin
  if p_from is null or p_to is null or p_expected is null or p_expected < 0 or p_to <= p_from
    or p_from < p_to - interval '7 days' then raise exception 'invalid reconciliation window'; end if;
  if not exists (select from atum_private.admin_mc_watermarks where source='cloudflare'
      and since_at<=p_from and through_at>=p_to) then return; end if;
  select coalesce(sum(requests),0),coalesce(bool_or(sample_interval>1),false) into actual,sampled
  from atum_private.admin_mc_download_hours where hour>=p_from and hour<p_to and status=200;
  perform atum_private.admin_mc_record_check('DMG fetches',actual,p_expected,'independent',
    case when sampled or p_sampled then greatest(2,ceil(p_expected * 0.05)) else 0 end);
end
$$;

create function atum.admin_mc_reconcile_synapse(p_from timestamptz,p_to timestamptz,p_active bigint,p_answers bigint,p_linked bigint,p_present bigint)
returns void language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if p_from is null or p_to is null or p_to <= p_from or p_from < p_to-interval '1 day'
    or p_active is null or p_answers is null or p_active < 0 or p_answers < 0
    or p_linked is null or p_present is null or p_present not between 0 and p_linked then
    raise exception 'invalid reconciliation window';
  end if;
  if not exists (select from atum_private.admin_mc_watermarks where source='synapse'
      and since_at<=p_from and through_at=p_to) then return; end if;
  perform atum_private.admin_mc_record_check('Linked Matrix users',p_linked,p_present,'independent');
  perform atum_private.admin_mc_record_check('Synapse active people',
    (select count(distinct a.person) from atum_private.admin_mc_native_activity a
      join atum_private.admin_mc_population p on p.id=a.person where a.at>=p_from and a.at<=p_to),p_active,'independent');
  perform atum_private.admin_mc_record_check('Synapse answered turns',
    (select count(*) from atum_private.admin_mc_native_activity a
      join atum_private.admin_mc_population p on p.id=a.person
      where a.kind='answer' and a.at>=p_from and a.at<=p_to),p_answers,'independent');
end
$$;

-- Keep the recorded invocations and app sends behind the 0435 counters and
-- daily series. Verified activity can advance last seen alongside those records.
-- Narrow replacements preserve 0553's provider model and pagination behavior.
do $$
declare source text; updated text;
begin
  select pg_get_functiondef('atum_private.admin_people_facts(uuid[])'::regprocedure) into source;
  updated := replace(source, $old$'last_active_at', act.last_active_at,$old$,
    $new$'last_active_at', greatest(act.last_active_at, atum_private.admin_mc_last_active(ids.id)),$new$);
  if source=updated then raise exception 'unexpected admin_people_facts predecessor'; end if;
  execute updated;

  select pg_get_functiondef('atum.admin_user_detail(uuid,integer,timestamptz,text)'::regprocedure) into source;
  updated := replace(source, $old$'connected', d.fleet_connected$old$, $new$'connected',
    coalesce(d.state='active' and d.fleet_connected
      and d.fleet_observed_at>extract(epoch from now())*1000-90000
      and d.fleet_observed_at<=extract(epoch from now())*1000,false)$new$);
  if source=updated then raise exception 'unexpected admin_user_detail predecessor'; end if;
  execute updated;
end
$$;

create function atum_private.admin_mc_erase_activity() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  delete from atum_private.admin_mc_native_activity where person=new.id;
  delete from atum_private.admin_mc_installations where person=new.id;
  return null;
end
$$;
create trigger admin_mc_erase_activity after update of state on atum.principals
  for each row when (old.state is distinct from new.state and new.state in ('deleting','deleted'))
  execute function atum_private.admin_mc_erase_activity();

alter table atum_private.admin_mc_native_activity enable row level security;
alter table atum_private.admin_mc_watermarks enable row level security;
alter table atum_private.admin_mc_download_hours enable row level security;
alter table atum_private.admin_mc_crash_free enable row level security;
alter table atum_private.admin_mc_release_manifest enable row level security;
alter table atum_private.admin_mc_installations enable row level security;
alter table atum_private.admin_mc_installation_days enable row level security;
alter table atum_private.admin_mc_checks enable row level security;
revoke all on atum_private.admin_mc_native_activity,atum_private.admin_mc_watermarks,
  atum_private.admin_mc_download_hours,atum_private.admin_mc_crash_free,atum_private.admin_mc_release_manifest,
  atum_private.admin_mc_installations,atum_private.admin_mc_installation_days,atum_private.admin_mc_checks,
  atum_private.admin_mc_population,atum_private.admin_mc_signals,atum_private.admin_mc_outcomes,
  atum_private.admin_mc_onboarding_answers
  from public,anon,authenticated,service_role,ledger_monitor;
revoke all on function atum.admin_mc_freshness(),atum.admin_mc_release_snapshot(),
  atum.admin_mc_reconciliation_snapshot(),atum.admin_mc_topups_ict(integer),
  atum.admin_mc_observe_installation(uuid,uuid,text,text,text,boolean),atum.admin_mc_synapse_scope(),
  atum.admin_mc_collect_synapse(timestamptz,timestamptz,jsonb,bigint),
  atum.admin_mc_collect_releases(timestamptz,timestamptz,text,jsonb),
  atum.admin_mc_collect_crash_free(timestamptz,timestamptz,jsonb),atum.admin_mc_reconcile(),
  atum.admin_mc_reconcile_downloads(timestamptz,timestamptz,bigint,boolean),
  atum.admin_mc_reconcile_synapse(timestamptz,timestamptz,bigint,bigint,bigint,bigint)
  from public,anon,authenticated,service_role,ledger_monitor;
revoke all on function atum_private.admin_mc_turn_key(text,text),atum_private.admin_mc_usage(timestamptz,timestamptz),
  atum_private.admin_mc_protons(numeric,numeric,numeric),atum_private.admin_mc_has_answer(uuid),
  atum_private.admin_mc_source(text,text,interval),atum_private.admin_mc_record_check(text,numeric,numeric,text,numeric),
  atum_private.admin_mc_erase_activity()
  from public,anon,authenticated,service_role,ledger_monitor;

grant execute on function atum.admin_mc_freshness(),atum.admin_mc_release_snapshot(),
  atum.admin_mc_reconciliation_snapshot(),atum.admin_mc_topups_ict(integer),
  atum.admin_mc_observe_installation(uuid,uuid,text,text,text,boolean) to service_role;
grant execute on function atum.admin_mc_collect_releases(timestamptz,timestamptz,text,jsonb),
  atum.admin_mc_collect_crash_free(timestamptz,timestamptz,jsonb),atum.admin_mc_reconcile(),
  atum.admin_mc_reconcile_downloads(timestamptz,timestamptz,bigint,boolean) to ledger_monitor;

create function atum.admin_mc_monitor_watermark(p_source text) returns timestamptz
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  select through_at from atum_private.admin_mc_watermarks
  where source=p_source and p_source in ('cloudflare','sentry')
$$;
revoke all on function atum.admin_mc_monitor_watermark(text) from public,anon,authenticated,service_role,ledger_monitor;
grant execute on function atum.admin_mc_monitor_watermark(text) to ledger_monitor;

-- A separate host-local collector role keeps Synapse identity metadata away
-- from the public-facing AWS monitor login.
do $$
begin
  if not exists(select from pg_roles where rolname='atum_admin_activity_collector') then
    create role atum_admin_activity_collector nologin;
  end if;
end
$$;
grant usage on schema atum to atum_admin_activity_collector;
grant execute on function atum.admin_mc_synapse_scope(),
  atum.admin_mc_collect_synapse(timestamptz,timestamptz,jsonb,bigint),
  atum.admin_mc_reconcile_synapse(timestamptz,timestamptz,bigint,bigint,bigint,bigint) to atum_admin_activity_collector;
revoke all on function atum_private.admin_mc_turn_key(text,text) from atum_admin_activity_collector;

commit;
