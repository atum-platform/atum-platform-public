-- 0435: owner admin console, people directory and per-person activity (owner 2026-11-10).
--
-- Owner ruling, verbatim: "console - i need far more visibility into users. Not seeing signups,
-- their email, their username etc. yet? Their activities? That's the most important thing".
-- This lifts 0311's "no emails" rule for the owner-only console. The functions below are its
-- data side; the Shell's /admin/people and /admin/people/[id] pages read them after the same
-- owner gate as /admin/dashboard and add each person's MAS account email and sign-in method
-- from one bulk MAS admin read (MAS owns email truth; the platform never stored it).
--
-- Functions (atum, STABLE, security definer, service_role only):
--   admin_report_people(p_limit)       every human principal, newest first, with one row of
--                                      facts each, plus sign-up and activity totals.
--   admin_user_detail(p_principal, p_limit, p_before_at, p_before_key)
--                                      one person: the same facts plus assistants, Team
--                                      Spaces, Macs, a 30-day per-day activity series and a
--                                      paginated 30-day activity timeline (newest first).
-- Function (atum_private, internal; nobody but the owner role may call it):
--   admin_people_facts(p_ids)          the shared per-person facts row, set-based.
--
-- What is never read: message bodies, reply text, routine instructions, tokens, keys,
-- ciphertext, checkout URLs, QR codes, bank account names/numbers or payment descriptions.
-- Counts, states, names, handles, Matrix IDs, amounts and timestamps only. The pinned Google
-- account email (0416) is the one email column read here.
--
-- Definitions used in the facts and series:
--   turns      assistant turns run for the person's assistants (atum.matrix_invocations.owner)
--   messages   the person's messages that reached an assistant or an app: top-level
--              invocations (no meeting follow-ups, group_depth 0 or none) plus app-bot turns
--              the person sent (app_bot_turns.sender_principal). Room chat that reached no
--              assistant or app lives only in Synapse and is not counted.
--   active     any turn or message, as in 0311's dashboard.
--   cloud      'trial' / 'paid' / 'trial_expired' / 'none', mirroring atum.cloud_entitlement
--              (read-only, without its owner checks), with its closed none-reasons.
--   today      the owner's calendar day in Asia/Ho_Chi_Minh; 7 d and 30 d are rolling windows.
--
-- Depends on the schema as of 0431 and nothing held or unapplied (no 0432, no reserved
-- numbers). Refund events are optional: 0190 is held in production, so its table is
-- read only when installed. No table, grant, trigger or data changes beyond these functions.
-- Rollback: supabase/rollbacks/0435_admin_people_reports.down.sql.
begin;

create function atum_private.admin_people_facts(p_ids uuid[])
returns table (id uuid, created_at timestamptz, facts jsonb)
language sql
stable
set search_path = pg_catalog, pg_temp
as $$
  with ids as (
    select p.id, p.state, p.created_at
    from atum.principals p
    where p.kind = 'human' and p.id = any(p_ids)
  ),
  ident as (
    select i.principal, i.issuer, i.subject from atum.principal_identities i join ids on ids.id = i.principal
  ),
  mx as (
    select h.principal, h.matrix_user from atum_private.human_matrix_users h join ids on ids.id = h.principal
  ),
  handle as (
    select a.principal, a.handle from atum_private.aliases a join ids on ids.id = a.principal
    where a.state = 'assigned'
  ),
  name as (
    select n.principal, nullif(btrim(n.display_name), '') as display_name
    from atum_private.principal_handle_names n join ids on ids.id = n.principal
  ),
  assistants as (
    select s.owner_principal as who,
           count(*) filter (where s.status = 'active') as active,
           count(*) as total,
           jsonb_agg(jsonb_build_object('id', s.id, 'name', s.display_name, 'status', s.status,
             'is_default', s.is_default) order by s.status, s.is_default desc, s.created_at) as list
    from atum.assistants s join ids on ids.id = s.owner_principal
    group by 1
  ),
  cloud as (
    select e.owner as who, count(distinct e.agent) as agents
    from atum_private.cloud_enrollments e join ids on ids.id = e.owner
    where e.kind = 'cloud' and e.state not in ('revoking', 'revoked')
    group by 1
  ),
  balance as (
    select a.principal as who,
      (coalesce((select x.balance from ledger.pgledger_accounts x where x.id = a.paid), 0)
       + coalesce((select x.balance from ledger.pgledger_accounts x where x.id = a.earned), 0)
       + coalesce((select x.balance from ledger.pgledger_accounts x where x.id = a.promo), 0))::bigint as available,
      coalesce((select sum(x.balance) from ledger.pgledger_accounts x
        where x.id in (a.held_paid, a.held_earned, a.held_promo)), 0)::bigint as held
    from ledger.principal_accounts a join ids on ids.id = a.principal
  ),
  activity as (
    select i.owner as who, i.created_at as at, 1 as turn,
           case when coalesce(i.group_depth, 0) = 0 then 1 else 0 end as message
    from atum.matrix_invocations i join ids on ids.id = i.owner
    union all
    select t.sender_principal, t.created_at, 0, 1
    from atum_private.app_bot_turns t join ids on ids.id = t.sender_principal
  ),
  act as (
    select who, max(at) as last_active_at,
           coalesce(sum(turn) filter (where at >= now() - interval '7 days'), 0) as turns_7d,
           coalesce(sum(message) filter (where at >= now() - interval '7 days'), 0) as messages_7d,
           coalesce(sum(turn) filter (where at >= now() - interval '30 days'), 0) as turns_30d,
           coalesce(sum(message) filter (where at >= now() - interval '30 days'), 0) as messages_30d
    from activity group by 1
  ),
  companies as (
    select m.member as who, count(*) as n,
           jsonb_agg(jsonb_build_object('id', m.company, 'name', w.display_name, 'role', m.role)
             order by w.display_name, m.company) as list
    from atum_private.company_memberships m
    join ids on ids.id = m.member
    join atum_private.company_workspaces w on w.principal = m.company
    where m.state = 'active' and w.retired_at is null
    group by 1
  ),
  google as (
    select g.owner, g.google_email, g.state from atum_private.google_connections g join ids on ids.id = g.owner
  ),
  verification as (
    select v.principal, v.tier from atum_private.account_verifications v join ids on ids.id = v.principal
  ),
  billing as (
    select ids.id as who,
      (select t.state from atum.cloud_trials t where t.owner = ids.id and t.state in ('preparing', 'active')
        order by t.offer_version desc limit 1) as open_trial_state,
      (select t.ends_at from atum.cloud_trials t where t.owner = ids.id and t.state in ('preparing', 'active')
        order by t.offer_version desc limit 1) as open_trial_ends_at,
      (select max(t.ends_at) from atum.cloud_trials t where t.owner = ids.id and t.ends_at is not null) as trial_ends_at,
      exists (select 1 from atum.cloud_trials t where t.owner = ids.id and t.state = 'expired') as trial_expired,
      exists (select 1 from atum.cloud_trials t where t.owner = ids.id) as any_trial,
      (select c.paid_through from atum.cloud_paid_access c where c.owner = ids.id) as paid_through,
      exists (select 1 from atum.cloud_wallet_funding f where f.owner = ids.id and f.wallet_for_cloud) as wallet_for_cloud
    from ids
  ),
  cloud_state as (
    select b.who, b.trial_ends_at, b.paid_through,
      case
        when b.open_trial_state = 'preparing'
          or (b.open_trial_state = 'active' and b.open_trial_ends_at > now()) then 'trial'
        when b.paid_through > now() or b.wallet_for_cloud then 'paid'
        when b.open_trial_state = 'active' or b.trial_expired then 'trial_expired'
        else 'none'
      end as state,
      case
        when b.open_trial_state = 'preparing'
          or (b.open_trial_state = 'active' and b.open_trial_ends_at > now()) then null
        when b.paid_through > now() then 'paid_access'
        when b.wallet_for_cloud then 'wallet'
        when b.open_trial_state = 'active' or b.trial_expired then null
        when b.any_trial then 'trial_not_accepted'
        when b.paid_through is not null then 'paid_lapsed'
        else 'no_offer'
      end as reason
    from billing b
  )
  select ids.id, ids.created_at, jsonb_build_object(
    'id', ids.id,
    'state', ids.state,
    'signed_up_at', ids.created_at,
    'issuer', ident.issuer,
    'mas_user', ident.subject,
    'matrix_user', mx.matrix_user,
    'handle', handle.handle,
    'display_name', name.display_name,
    'verification', verification.tier,
    'google_email', google.google_email,
    'google_state', google.state,
    'assistants', jsonb_build_object(
      'active', coalesce(assistants.active, 0),
      'total', coalesce(assistants.total, 0),
      'list', coalesce(assistants.list, '[]'::jsonb)),
    'cloud', jsonb_build_object(
      'agents', coalesce(cloud.agents, 0),
      'state', cloud_state.state,
      'reason', cloud_state.reason,
      'trial_ends_at', cloud_state.trial_ends_at,
      'paid_through', cloud_state.paid_through),
    'protons', jsonb_build_object(
      'unit', 'micro_proton',
      'available', coalesce(balance.available, 0),
      'held', coalesce(balance.held, 0)),
    'last_active_at', act.last_active_at,
    'turns_7d', coalesce(act.turns_7d, 0),
    'messages_7d', coalesce(act.messages_7d, 0),
    'turns_30d', coalesce(act.turns_30d, 0),
    'messages_30d', coalesce(act.messages_30d, 0),
    'companies', jsonb_build_object(
      'count', coalesce(companies.n, 0),
      'list', coalesce(companies.list, '[]'::jsonb))
  )
  from ids
  left join ident on ident.principal = ids.id
  left join mx on mx.principal = ids.id
  left join handle on handle.principal = ids.id
  left join name on name.principal = ids.id
  left join verification on verification.principal = ids.id
  left join google on google.owner = ids.id
  left join assistants on assistants.who = ids.id
  left join cloud on cloud.who = ids.id
  left join cloud_state on cloud_state.who = ids.id
  left join balance on balance.who = ids.id
  left join act on act.who = ids.id
  left join companies on companies.who = ids.id;
$$;

-- Every person, newest first (capped at p_limit, at most 5,000), and the directory totals.
create function atum.admin_report_people(p_limit integer default 5000)
returns jsonb
language sql
stable
security definer
set search_path = pg_catalog, pg_temp
as $$
  with v as (
    select greatest(1, least(coalesce(p_limit, 5000), 5000)) as n,
           ((now() at time zone 'Asia/Ho_Chi_Minh')::date::timestamp at time zone 'Asia/Ho_Chi_Minh') as today_start
  ),
  humans as (
    select p.id, p.created_at from atum.principals p where p.kind = 'human'
  ),
  newest as (
    select h.id from humans h cross join v order by h.created_at desc, h.id desc limit (select n from v)
  ),
  recent as (
    select i.owner as who, i.created_at as at from atum.matrix_invocations i
    where i.created_at >= now() - interval '7 days'
    union all
    select t.sender_principal, t.created_at from atum_private.app_bot_turns t
    where t.sender_principal is not null and t.created_at >= now() - interval '7 days'
  ),
  active as (
    select r.who, r.at from recent r join humans h on h.id = r.who
  )
  select jsonb_build_object(
    'generated_at', now(),
    'time_zone', 'Asia/Ho_Chi_Minh',
    'totals', jsonb_build_object(
      'people', (select count(*) from humans),
      'signups_today', (select count(*) from humans, v where humans.created_at >= v.today_start),
      'signups_7d', (select count(*) from humans where created_at >= now() - interval '7 days'),
      'signups_30d', (select count(*) from humans where created_at >= now() - interval '30 days'),
      'active_today', (select count(distinct who) from active, v where active.at >= v.today_start),
      'active_7d', (select count(distinct who) from active)
    ),
    'truncated', (select count(*) from humans) > (select n from v),
    'people', coalesce((
      select jsonb_agg(f.facts order by f.created_at desc, f.id desc)
      from atum_private.admin_people_facts(array(select id from newest)) f
    ), '[]'::jsonb)
  );
$$;

-- One person. Null when the id is not a human principal. Timeline: the last 30 days, newest
-- first, p_limit (1..100) events per page; the next page starts strictly before the cursor
-- (p_before_at, p_before_key) the previous page returned as "next".
create function atum.admin_user_detail(
  p_principal uuid,
  p_limit integer default 50,
  p_before_at timestamptz default null,
  p_before_key text default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = pg_catalog, pg_temp
as $$
declare
  refund_events jsonb := '[]'::jsonb;
begin
  -- Dynamic SQL is required: a static reference would resolve the held-only table
  -- even on installations where refunds have never been enabled. Project only the
  -- timeline fields, scoped to this human and the same 30-day window.
  if to_regclass('atum_private.matrix_proton_topup_refunds') is not null then
    execute $refunds$
      select coalesce(jsonb_agg(jsonb_build_object(
        'created_at', r.created_at, 'id', r.id, 'category', r.category,
        'state', r.state, 'refunded_paid_micro_protons', r.refunded_paid_micro_protons,
        'amount_vnd', r.amount_vnd)), '[]'::jsonb)
      from atum_private.matrix_proton_topup_refunds r
      join atum.principals p on p.id = r.owner and p.kind = 'human'
      where r.owner = $1 and r.created_at >= now() - interval '30 days'
    $refunds$ into refund_events using p_principal;
  end if;

  return (with person as (
    select p.id, p.created_at from atum.principals p where p.id = p_principal and p.kind = 'human'
  ),
  v as (
    select greatest(1, least(coalesce(p_limit, 50), 100)) as n,
           now() - interval '30 days' as since,
           (now() at time zone 'Asia/Ho_Chi_Minh')::date as today
  ),
  agents as (
    select s.principal as agent, s.id, s.display_name from atum.assistants s join person on person.id = s.owner_principal
    where s.principal is not null
  ),
  ev as (
    select person.created_at as at, 'signup:' || person.id::text as key, 'signup' as kind,
           'Signed up' as summary, null::text as assistant, null::text as model, null::text as outcome,
           null::numeric as duration_seconds, null::bigint as charged_micro_protons,
           null::bigint as amount_micro_protons, null::bigint as amount_vnd, null::text as place
    from person

    union all
    select a.created_at, 'handle:' || a.id::text, 'handle',
           initcap(a.action) || ' @' || a.handle, null, null, a.to_state, null, null, null, null, null
    from atum_private.alias_events a join person on person.id = a.principal

    union all
    select s.created_at, 'assistant:' || s.id::text, 'assistant',
           'Assistant created' || case when s.status = 'retired' then ' (now retired)' else '' end,
           s.display_name, null, s.status, null, null, null, null, null
    from atum.assistants s join person on person.id = s.owner_principal

    union all
    select m.requested_at, 'move:' || m.move_id::text, 'move',
           'Move ' || m.source_kind || ' → ' || m.target_kind || ' (' || replace(m.intent, '_', ' ') || ')',
           ag.display_name, null,
           m.status || coalesce(': ' || coalesce(m.abort_reason, m.owner_failure_reason), ''),
           case when m.terminal_at is not null then round(extract(epoch from (m.terminal_at - m.requested_at))::numeric, 1) end,
           null, null, null, m.target_kind
    from atum_private.agent_home_moves m join person on person.id = m.owner_principal
    left join agents ag on ag.agent = m.agent_principal

    union all
    select e.created_at, 'enrollment:' || e.id::text, 'cloud',
           case e.kind when 'cloud' then 'Cloud enrollment' when 'owner_reader' then 'Owner reader enrollment'
             else 'Enrollment (' || replace(e.kind, '_', ' ') || ')' end,
           ag.display_name, null, e.state, null, null, null, null, 'cloud'
    from atum_private.cloud_enrollments e join person on person.id = e.owner
    left join agents ag on ag.agent = e.agent

    union all
    select x.at, 'trial:' || t.offer_version || ':' || x.what, 'trial', x.summary, null, null, t.state,
           null, null, null, null, 'cloud'
    from atum.cloud_trials t join person on person.id = t.owner
    cross join lateral (values
      (t.starts_at, 'start', 'Cloud trial started'),
      (case when t.ends_at <= now() then t.ends_at end, 'end', 'Cloud trial ended'),
      (t.declined_at, 'declined', 'Cloud trial declined')
    ) as x(at, what, summary)
    where x.at is not null

    union all
    select i.created_at, 'turn:' || i.fence::text, 'turn',
           case when coalesce(i.group_depth, 0) > 0 then 'Meeting turn'
             when i.group_mode is not null then 'Group turn' else 'Turn' end,
           ag.display_name, pin.requested_alias,
           coalesce(o.outcome, i.state),
           case when o.settled_at is not null and o.settled_at >= i.created_at
             then round(extract(epoch from (o.settled_at - i.created_at))::numeric, 1) end,
           case when r.id is null then null
             else (case when r.funding = 'wallet' then coalesce(r.settled_model_micro_protons, 0) else 0 end)
               + coalesce((select sum(u.charged_micro_protons) from ledger.usage_lines u
                   where u.payer = person.id and u.source_reference = 'cloud_turn:' || r.id::text), 0)::bigint end,
           null, null,
           case when o.invocation is not null or r.id is not null then 'cloud' else 'mac' end
    from atum.matrix_invocations i join person on person.id = i.owner
    left join agents ag on ag.agent = i.agent
    left join atum_private.cloud_invocation_outcomes o on o.invocation = i.fence
    left join atum_private.execution_model_pins pin on pin.task_id = i.task_id
    left join lateral (
      select c.* from atum.cloud_admission_reservations c
      where c.owner = person.id and c.agent = i.agent and c.subject ->> 'kind' = 'turn'
        and c.subject ->> 'roomId' = i.room and c.subject ->> 'eventId' = i.event
      order by c.created_at desc limit 1
    ) r on true
    where i.created_at >= (select since from v)

    union all
    select c.created_at, 'occurrence:' || c.id::text,
           case c.kind when 'scheduled' then 'routine' when 'followup_sweep' then 'sweep' else 'nudge' end,
           case c.kind when 'scheduled' then 'Routine run' when 'followup_sweep' then 'Follow-up sweep'
             else 'Warm-up nudge ' || coalesce(c.sweep_warmup_index::text, '') end,
           ag.display_name, null,
           concat_ws(' · ', coalesce(c.outcome, c.state), c.skip_reason, nullif(c.outcome_code, c.outcome),
             coalesce(c.sweep_terminal_disposition, c.delivery_disposition, c.outcome_disposition)),
           null, null, null, null, c.execution_home
    from atum_private.cloud_occurrences c join person on person.id = c.owner
    left join agents ag on ag.agent = c.agent
    where c.created_at >= (select since from v)

    union all
    select r.created_at, 'app_start:' || r.request_id::text, 'app_start', 'Started chat with ' || r.slug,
           null, null, concat_ws(' · ', r.state, nullif(r.reason, '')), null, null, null, null, null
    from atum_private.app_bot_start_requests r join person on person.id = r.owner

    union all
    select t.created_at, 'app_message:' || t.id::text, 'app_message', 'Message to ' || coalesce(a.slug, 'app'),
           null, null, concat_ws(' · ', t.state, t.outcome_code, t.undeliverable_reason), null, null, null, null, t.room_kind
    from atum_private.app_bot_turns t join person on person.id = t.sender_principal
    left join atum.apps a on a.id = t.app_id
    where t.created_at >= (select since from v)

    union all
    select o.created_at, 'ledger:' || o.id::text, 'money',
           case o.kind when 'topup' then 'Proton top-up credited' when 'grant_promo' then 'Promo Protons granted'
             when 'settle_purchase' then 'Store purchase' when 'agent_hire' then 'Assistant hired'
             when 'agent_hire_renewal' then 'Hire renewed' when 'reverse' then 'Refund (reversal)'
             when 'claw_back' then 'Claw-back' when 'cloud_trial_grant' then 'Cloud trial grant'
             when 'company_member_transfer' then 'Team Space wallet transfer' when 'usage_storage' then 'Storage usage'
             when 'usage_email' then 'Invite email usage' else replace(o.kind, '_', ' ') end,
           null, null, null, null, null,
           (select sum(e.amount)::bigint from ledger.pgledger_entries e
              join ledger.pgledger_transfers tr on tr.id = e.transfer_id
              join ledger.principal_accounts pa on pa.principal = person.id
             where tr.metadata ->> 'operation' = o.id::text
               and e.account_id in (pa.paid, pa.earned, pa.promo, pa.held_paid, pa.held_earned, pa.held_promo)),
           null, null
    from ledger.operations o join person on person.id = o.principal
    where o.kind not in ('hold', 'settle_usage', 'release', 'cloud_admission_settle')

    union all
    select o.created_at, 'topup_order:' || o.id::text, 'money',
           'Top-up order ' || o.pack_id || case when o.purchased_by is not null and o.purchased_by <> o.owner
             then ' (paid by someone else)' when o.owner <> person.id then ' (for someone else)' else '' end,
           null, null, o.status || coalesce(' at ' || to_char(o.paid_at at time zone 'UTC', 'YYYY-MM-DD HH24:MI') || ' UTC', ''),
           null, null, o.paid_micro_protons + o.bonus_micro_protons, o.amount_vnd, null
    from atum_private.matrix_proton_topup_orders o join person on person.id in (o.owner, o.purchased_by)

    union all
    select r.created_at, 'topup_refund:' || r.id::text, 'money', 'Top-up refund (' || replace(r.category, '_', ' ') || ')',
           null, null, r.state, null, null, -r.refunded_paid_micro_protons, r.amount_vnd, null
    from jsonb_to_recordset(refund_events) as r(
      created_at timestamptz, id uuid, category text, state text,
      refunded_paid_micro_protons bigint, amount_vnd bigint)

    union all
    select x.at, 'membership:' || m.company::text || ':' || x.what, 'team_space', x.summary || coalesce(' ' || w.display_name, ''),
           null, null, m.role || ' · ' || m.state, null, null, null, null, null
    from atum_private.company_memberships m join person on person.id = m.member
    left join atum_private.company_workspaces w on w.principal = m.company
    cross join lateral (values
      (m.created_at, 'added',
        case when m.accepted_at = m.created_at then 'Joined Team Space' else 'Invited to Team Space' end),
      (case when m.accepted_at <> m.created_at then m.accepted_at end, 'joined', 'Joined Team Space')
    ) as x(at, what, summary)
    where x.at is not null

    union all
    select w.created_at, 'company:' || w.principal::text, 'team_space', 'Created Team Space ' || w.display_name,
           null, null, case when w.retired_at is null then 'active' else 'retired' end, null, null, null, null, null
    from atum_private.company_workspaces w join person on person.id = w.created_by

    union all
    select x.at, 'device:' || d.device_service_id::text || ':' || x.what, 'device', x.summary || ' ' || d.display_name,
           null, null, d.platform || coalesce(' ' || d.os_version, ''), null, null, null, null, 'mac'
    from atum_private.device_services d join person on person.id = d.owner_principal
    cross join lateral (values (d.created_at, 'added', 'Connected'), (d.revoked_at, 'revoked', 'Disconnected')) as x(at, what, summary)
    where x.at is not null

    union all
    select g.connected_at, 'google:' || g.revision::text, 'google', 'Google connected', null, null, g.state,
           null, null, null, null, null
    from atum_private.google_connections g join person on person.id = g.owner
    where g.connected_at is not null

    union all
    select a.created_at, 'verification:' || a.id::text, 'verification',
           'Verification ' || coalesce(a.from_tier, 'none') || ' → ' || coalesce(a.to_tier, 'none'),
           null, null, a.action, null, null, null, null, null
    from atum_private.account_verification_events a join person on person.id = a.principal
  ),
  windowed as (
    select * from ev, v
    where ev.at is not null and ev.at >= v.since
      and (p_before_at is null or (ev.at, ev.key) < (p_before_at, coalesce(p_before_key, '')))
  ),
  page as (
    select * from windowed order by at desc, key desc limit (select n + 1 from v)
  ),
  shown as (
    select * from page order by at desc, key desc limit (select n from v)
  ),
  days as (
    select d::date as day from v, generate_series(v.today - 29, v.today, interval '1 day') d
  ),
  daily as (
    select (i.created_at at time zone 'Asia/Ho_Chi_Minh')::date as day, 1 as turn,
           case when coalesce(i.group_depth, 0) = 0 then 1 else 0 end as message
    from atum.matrix_invocations i join person on person.id = i.owner
    where i.created_at >= now() - interval '31 days'
    union all
    select (t.created_at at time zone 'Asia/Ho_Chi_Minh')::date, 0, 1
    from atum_private.app_bot_turns t join person on person.id = t.sender_principal
    where t.created_at >= now() - interval '31 days'
  )
  select case when not exists (select 1 from person) then null else jsonb_build_object(
    'generated_at', now(),
    'time_zone', 'Asia/Ho_Chi_Minh',
    'profile', (select f.facts from atum_private.admin_people_facts(array[p_principal]) f),
    'assistants', coalesce((
      select jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
        'id', s.id, 'name', s.display_name, 'status', s.status, 'is_default', s.is_default,
        'created_at', s.created_at, 'agent', s.principal,
        'model', mc.model, 'effort', mc.effort,
        'home', pl.location_kind,
        'cloud', (select e.state from atum_private.cloud_enrollments e
          where e.owner = s.owner_principal and e.agent = s.principal and e.kind = 'cloud'
          order by e.created_at desc limit 1),
        'turns_30d', (select count(*) from atum.matrix_invocations i
          where i.owner = s.owner_principal and i.agent = s.principal and i.created_at >= now() - interval '30 days')
      )) order by s.status, s.is_default desc, s.created_at)
      from atum.assistants s join person on person.id = s.owner_principal
      left join atum_private.matrix_model_choices mc on mc.owner = s.owner_principal and mc.agent = s.principal
      left join atum_private.agent_home_placements pl on pl.owner_principal = s.owner_principal and pl.agent_principal = s.principal
    ), '[]'::jsonb),
    'companies', coalesce((
      select jsonb_agg(jsonb_build_object('id', m.company, 'name', w.display_name, 'role', m.role, 'state', m.state,
        'invited_at', m.created_at, 'joined_at', m.accepted_at, 'retired', w.retired_at is not null)
        order by m.created_at desc)
      from atum_private.company_memberships m join person on person.id = m.member
      left join atum_private.company_workspaces w on w.principal = m.company
    ), '[]'::jsonb),
    'devices', coalesce((
      select jsonb_agg(jsonb_build_object('id', d.device_service_id, 'name', d.display_name, 'platform', d.platform,
        'os_version', d.os_version, 'state', d.state, 'added_at', d.created_at, 'revoked_at', d.revoked_at,
        'connected', d.fleet_connected) order by d.created_at desc)
      from atum_private.device_services d join person on person.id = d.owner_principal
    ), '[]'::jsonb),
    'days', (
      select jsonb_agg(jsonb_build_object('day', days.day,
        'turns', coalesce((select sum(turn) from daily where daily.day = days.day), 0),
        'messages', coalesce((select sum(message) from daily where daily.day = days.day), 0)) order by days.day)
      from days
    ),
    'events', coalesce((
      select jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
        'at', s.at, 'key', s.key, 'kind', s.kind, 'summary', s.summary, 'assistant', s.assistant,
        'model', s.model, 'outcome', s.outcome, 'duration_seconds', s.duration_seconds,
        'charged_micro_protons', s.charged_micro_protons, 'amount_micro_protons', s.amount_micro_protons,
        'amount_vnd', s.amount_vnd, 'place', s.place)) order by s.at desc, s.key desc)
      from shown s
    ), '[]'::jsonb),
    'next', case when (select count(*) from page) > (select n from v) then (
      select jsonb_build_object('before_at', s.at, 'before_key', s.key)
      from shown s order by s.at, s.key limit 1) end
  ) end);
end;
$$;

revoke all on function atum_private.admin_people_facts(uuid[]) from public, anon, authenticated, service_role;
do $$
declare
  f text;
begin
  foreach f in array array[
    'atum.admin_report_people(integer)',
    'atum.admin_user_detail(uuid,integer,timestamptz,text)'
  ] loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
    execute format('grant execute on function %s to service_role', f);
  end loop;
end $$;

commit;
