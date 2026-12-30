-- 0236: cloud health facts for the alarms (reliability program R7, handoff A3, FC section 5.4).
--
-- Why: today nothing reads the platform database to learn that an agent is silent. A cloud
-- agent can lose its lease, be held by a Mac that should only be a standby, flap between
-- holders all night, or have its funding denied, and none of it is visible: the controller
-- writes only to journald, a denied admission raises (so the denial row rolls back with it,
-- 0222:236), and the lease table keeps only the current holder. This migration adds the three
-- read/record paths the alarms need and changes nobody's answer:
--
--   1. atum.cloud_health() -- one STABLE, read-only function returning a flat jsonb of
--      COUNTS ONLY (no identifier, no name, no room, no content). The atum-monitor Lambda
--      (infra/aws/monitoring) reads it every five minutes and publishes each count to
--      CloudWatch, where infra/aws/prod/cloud-health.tf alarms on it. It never calls
--      atum.cloud_entitlement() or atum.matrix_execution_status() (both write); it reads
--      tables only. Definitions: docs/operations/cloud-health.md.
--   2. atum_private.matrix_lease_term_log -- one row per new lease TERM (a new token), written
--      by a trigger on atum_private.matrix_executor_leases, so "takeovers per agent per day"
--      can be counted. The lease table keeps only the current holder; cloud_lease_generations
--      only counts terms. The trigger cannot fail a lease call (its body swallows its own
--      errors), fires only when a term starts, not on renewals, and only ever inserts.
--   3. atum_private.cloud_admission_denial_log + a wrapper on atum.cloud_controller_invocation
--      that makes budget_exhausted / trial_expired / entitlement_required VISIBLE without
--      changing who is denied. The inner function still raises matrix_denied; the wrapper
--      catches exactly that (a sub-transaction, so every effect of the denied call is rolled
--      back, including the cloud_admission_denials row, exactly as before), records one
--      hourly counter row, and returns the private committed-error envelope
--      {"_cloudError":{"status":403,"reason":...}} that 0168 introduced for not_preferred.
--      apps/shell translates it to the SAME 403 + reason the RPC error produced
--      (cloud-execution-authority.ts, committedCloudResult). DEPLOY ORDER: that Shell change
--      must be live BEFORE this migration is applied, or a denial would reach the controller
--      as a 503 instead of a 403 (runbook: docs/operations/2026-10-17-r7-observability-alarms.md).
--      Only operation dispatch, and only those three reasons, is converted; everything else
--      (claim, complete, recover, busy, stale_term, invalid input ...) re-raises unchanged
--      (0183 pins that a claim after the trial's end raises). If recording fails, the
--      original matrix_denied is raised unchanged. The wrapper only inserts or bumps one counter
--      row: it never deletes.
--   4. atum_private.cloud_health_retention() -- the retention of both logs (14 days of lease
--      terms, 30 days of denial counters), run hourly by pg_cron (job atum-cloud-health-retention,
--      the same mechanism as atum-managed-response-retention in 0128), in bounded batches. Neither
--      the lease trigger nor the dispatch wrapper deletes anything: both are hot paths and a
--      retention scan there would sit inside a user-facing lease or dispatch transaction.
--
-- Grants: atum.cloud_health() is executable by ledger_monitor only (the read-only login the
-- monitor already uses for the production ledger check, ledger_monitor_login), which needs
-- USAGE on schema atum to resolve the name; it has no privilege on any atum table.
--
-- The guard refuses anything but 0226's wrapper body, by md5 of its source (production's and a
-- full replay's on 2026-10-17). A later lane that changes it must rebase this migration.
-- Rollback: supabase/rollbacks/0236_cloud_health.down.sql.
begin;
set local lock_timeout = '5s';

do $$
begin
  if to_regprocedure('atum.cloud_controller_invocation(uuid,jsonb)') is null
    or md5((select prosrc from pg_proc where oid = to_regprocedure('atum.cloud_controller_invocation(uuid,jsonb)')))
      is distinct from '301e346f0801f991e81d486392b02d95' then
    raise exception '0236 refused: cloud_controller_invocation is not 0226''s reviewed wrapper';
  end if;
  if to_regprocedure('atum.cloud_health()') is not null
    or to_regclass('atum_private.matrix_lease_term_log') is not null
    or to_regclass('atum_private.cloud_admission_denial_log') is not null
    or to_regprocedure('atum_private.cloud_controller_invocation_pre_0236(uuid,jsonb)') is not null
    or to_regprocedure('atum_private.cloud_health_retention(integer)') is not null then
    raise exception '0236 refused: its objects already exist';
  end if;
  if not exists (select 1 from pg_roles where rolname = 'ledger_monitor') then
    raise exception '0236 refused: the ledger_monitor role is missing (0143)';
  end if;
end $$;

-- ── Lease terms ───────────────────────────────────────────────────────────────────────

create table atum_private.matrix_lease_term_log (
  id bigint generated always as identity primary key,
  agent uuid not null references atum.principals(id) on delete cascade,
  owner uuid not null references atum.principals(id) on delete cascade,
  executor uuid not null,
  executor_kind text,
  token uuid not null,
  started_at timestamptz not null,
  previous_executor uuid,
  takeover boolean not null
);
create index matrix_lease_term_log_agent on atum_private.matrix_lease_term_log (agent, id desc);
create index matrix_lease_term_log_started on atum_private.matrix_lease_term_log (started_at);
alter table atum_private.matrix_lease_term_log enable row level security;
revoke all on atum_private.matrix_lease_term_log
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

-- A takeover is a new term held by a different executor than the agent's previous term.
-- The first term after this migration has no predecessor and is not a takeover.
create function atum_private.matrix_lease_term_record() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_previous uuid; v_kind text;
begin
  begin
    select l.executor into v_previous from atum_private.matrix_lease_term_log l
      where l.agent = new.agent order by l.id desc limit 1;
    select x.kind into v_kind from atum.matrix_executors x where x.id = new.executor;
    insert into atum_private.matrix_lease_term_log
      (agent, owner, executor, executor_kind, token, started_at, previous_executor, takeover)
      values (new.agent, new.owner, new.executor, v_kind, new.token, new.acquired_at, v_previous,
        v_previous is not null and v_previous <> new.executor);
  exception when others then
    -- Never let observability fail a lease call.
    raise warning 'matrix_lease_term_record skipped (%)', sqlstate;
  end;
  return null;
end $$;
revoke all on function atum_private.matrix_lease_term_record()
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

create trigger matrix_lease_term_insert after insert on atum_private.matrix_executor_leases
  for each row execute function atum_private.matrix_lease_term_record();
create trigger matrix_lease_term_change after update of token on atum_private.matrix_executor_leases
  for each row when (old.token is distinct from new.token)
  execute function atum_private.matrix_lease_term_record();

-- ── Admission denials ─────────────────────────────────────────────────────────────────

-- One counter row per agent, reason and hour; never a room, event or content.
create table atum_private.cloud_admission_denial_log (
  agent uuid not null references atum.principals(id) on delete cascade,
  owner uuid not null references atum.principals(id) on delete cascade,
  reason text not null check (reason in ('budget_exhausted', 'trial_expired', 'entitlement_required')),
  hour timestamptz not null,
  denials integer not null check (denials > 0),
  first_at timestamptz not null,
  last_at timestamptz not null,
  primary key (agent, reason, hour)
);
create index cloud_admission_denial_log_hour on atum_private.cloud_admission_denial_log (hour);
alter table atum_private.cloud_admission_denial_log enable row level security;
revoke all on atum_private.cloud_admission_denial_log
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

alter function atum.cloud_controller_invocation(uuid, jsonb) set schema atum_private;
alter function atum_private.cloud_controller_invocation(uuid, jsonb) rename to cloud_controller_invocation_pre_0236;

create function atum.cloud_controller_invocation(p_controller uuid, p_input jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_message text; v_detail text; v_executor uuid; v_owner uuid; v_agent uuid; v_now timestamptz;
begin
  begin
    return atum_private.cloud_controller_invocation_pre_0236(p_controller, p_input);
  exception when raise_exception then
    get stacked diagnostics v_message = message_text, v_detail = pg_exception_detail;
    if v_message is distinct from 'matrix_denied' or jsonb_typeof(p_input) is distinct from 'object'
        or p_input->>'operation' is distinct from 'dispatch'
        or v_detail is null or v_detail not in ('budget_exhausted', 'trial_expired', 'entitlement_required') then
      raise;
    end if;
    -- Everything the denied call did is already undone (this handler runs after the
    -- sub-transaction rolled back). Record the fact, or fail exactly as before.
    begin
      v_executor := case when coalesce(p_input->>'executorId', '') ~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
        then (p_input->>'executorId')::uuid end;
      select e.owner, e.agent into v_owner, v_agent from atum_private.cloud_enrollments e
        where e.executor = v_executor and e.controller = p_controller and e.kind = 'cloud';
      if v_agent is null then raise exception 'unrecorded'; end if;
      v_now := clock_timestamp();
      insert into atum_private.cloud_admission_denial_log as d(agent, owner, reason, hour, denials, first_at, last_at)
        values (v_agent, v_owner, v_detail, date_trunc('hour', v_now), 1, v_now, v_now)
        on conflict (agent, reason, hour)
        do update set denials = d.denials + 1, last_at = excluded.last_at;
    exception when others then
      raise exception 'matrix_denied' using detail = v_detail;
    end;
    return jsonb_build_object('_cloudError', jsonb_build_object('status', 403, 'reason', v_detail));
  end;
end $$;

revoke all on function atum_private.cloud_controller_invocation_pre_0236(uuid, jsonb)
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;
revoke all on function atum.cloud_controller_invocation(uuid, jsonb)
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;
grant execute on function atum.cloud_controller_invocation(uuid, jsonb) to service_role;

-- ── Retention ─────────────────────────────────────────────────────────────────────────

-- Both logs are observability only, so their retention runs on a schedule, never inside the call that
-- writes them: 14 days of lease terms (the alarms read 24 hours), 30 days of denial counters. A bounded
-- batch per log (10,000 rows, the oldest first, rows another session holds are skipped) keeps one run
-- short whatever the backlog. Sizing: a term row is about 260 bytes with its three indexes. An agent
-- starts a handful of terms a day (deploys, lapses, takeovers): at 20 a day 100 agents hold 28,000 rows
-- (about 7 MB) for 14 days, and a lease that lapsed and was re-taken every minute would be 1,440 a day,
-- which the takeover alarm pages on long before. A denial row is one per agent, reason and hour, at
-- most 72 a day per agent, about 430 KB per agent a month. 10,000 rows an hour is 240,000 a day per
-- log, above even the flapping case (100 agents x 1,440 = 144,000).
-- The caller is pg_cron (owner: the migration role); nobody else may execute it.
create function atum_private.cloud_health_retention(p_batch integer default 10000) returns integer
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_terms integer; v_denials integer;
begin
  if p_batch is null or p_batch not between 1 and 20000 then
    raise exception 'invalid_request' using errcode = '22023';
  end if;
  with old_terms as (
    select o.id from atum_private.matrix_lease_term_log o
      where o.started_at < clock_timestamp() - interval '14 days'
      order by o.started_at limit p_batch for update skip locked)
  delete from atum_private.matrix_lease_term_log t using old_terms where t.id = old_terms.id;
  get diagnostics v_terms = row_count;
  with old_hours as (
    select d.agent, d.reason, d.hour from atum_private.cloud_admission_denial_log d
      where d.hour < clock_timestamp() - interval '30 days'
      order by d.hour limit p_batch for update skip locked)
  delete from atum_private.cloud_admission_denial_log t using old_hours h
    where t.agent = h.agent and t.reason = h.reason and t.hour = h.hour;
  get diagnostics v_denials = row_count;
  return v_terms + v_denials;
end $$;
revoke all on function atum_private.cloud_health_retention(integer)
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

-- The database cron is the existing scheduler (0128, 0158). Without pg_cron the function stays callable
-- by an operator and the logs only grow; nothing else depends on the job.
do $$
declare v_job bigint;
begin
  -- Both the scheduler and its job table must exist: a CI step stubs cron.schedule without cron.job.
  if to_regclass('cron.job') is not null and to_regprocedure('cron.schedule(text,text,text)') is not null then
    select jobid into v_job from cron.job where jobname = 'atum-cloud-health-retention' limit 1;
    if v_job is not null then perform cron.unschedule(v_job); end if;
    perform cron.schedule('atum-cloud-health-retention', '25 * * * *', 'select atum_private.cloud_health_retention()');
  end if;
end $$;

-- ── atum.cloud_health() ───────────────────────────────────────────────────────────────

create function atum.cloud_health() returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_now timestamptz := clock_timestamp();
  v_agents integer; v_primary integer; v_no_term integer; v_mac_holding integer; v_silent integer; v_not_active integer;
  v_takeover_max integer; v_takeover_over integer; v_takeover_total integer; v_terms integer;
  v_queued integer; v_taken integer; v_stuck integer;
  v_uncertain_1h integer; v_uncertain_24h integer; v_answered_24h integer; v_failed_24h integer;
  v_denied_1h integer; v_denied_24h integer; v_denied_budget integer; v_denied_trial integer; v_denied_entitlement integer;
  v_refused integer; v_refused_reasons jsonb;
  v_mode_orphans integer; v_policy_backed integer; v_open_expired integer; v_revisions integer;
begin
  -- The cloud population: agents with an active, trusted cloud enrollment on an executor that is
  -- not revoked, whose agent is active. "Primary" means cloud is the first ENABLED destination of
  -- the agent's saved policy (no policy: the agent's legacy answering mode is cloud). An agent
  -- ordered behind a Mac, or with cloud disabled, is not primary: a Mac holding its term is then
  -- by design and its missing cloud term is not a fault. Presence is expected only from a primary agent
  -- whose term no other executor holds: a policy-backed agent that is paused, ordered behind a Mac,
  -- cloud-disabled or covered by a Mac is answered by the lease gate without recording presence
  -- (0224), so its seen_at goes stale although the controller is alive. Those cases are
  -- no_term / mac_holding territory, not presence_silent.
  with cloud as (
    select e.owner, e.agent, e.executor, e.updated_at,
      case when pol.agent is null then m.answering_mode = 'cloud'
        else coalesce((select u.d from unnest(pol.destination_order) with ordinality u(d, o)
                        where not (u.d = any (pol.disabled)) order by u.o limit 1), 'none') = 'cloud' end as is_primary,
      exists (select 1 from atum_private.matrix_executor_leases l
        where l.agent = e.agent and l.owner = e.owner and l.executor = e.executor and l.expires_at > v_now) as has_cloud_term,
      exists (select 1 from atum_private.matrix_executor_leases l
        join atum.matrix_executors lx on lx.id = l.executor
        where l.agent = e.agent and l.owner = e.owner and l.expires_at > v_now and lx.kind = 'local'
          and l.acquired_at < v_now - interval '5 minutes'
          and not exists (select 1 from atum.matrix_invocations i
            where i.agent = e.agent and i.executor = l.executor and i.state in ('claimed', 'dispatched')
              and i.expires_at > v_now)) as mac_holds_idle,
      -- Another executor (a Mac) holds a live term: the cloud controller is polling but the lease gate
      -- (0224) answers it without recording presence, so a stale seen_at is expected, not a fault.
      exists (select 1 from atum_private.matrix_executor_leases l
        where l.agent = e.agent and l.owner = e.owner and l.expires_at > v_now and l.executor <> e.executor) as is_displaced,
      coalesce(pr.seen_at, e.updated_at) < v_now - interval '5 minutes' as is_silent
    from atum_private.cloud_enrollments e
    join atum.matrix_agents m on m.principal = e.agent and m.owner = e.owner
    join atum.matrix_executors x on x.id = e.executor and x.kind = 'cloud' and x.state in ('rotating', 'active')
    join atum.principals p on p.id = e.agent and p.kind = 'agent' and p.state = 'active'
    left join atum_private.matrix_execution_policies pol on pol.agent = e.agent and pol.owner = e.owner
    left join atum_private.cloud_presence pr on pr.agent = e.agent and pr.owner = e.owner
    where e.kind = 'cloud' and e.state = 'active' and e.trust = 'trusted'
  )
  select count(*), count(*) filter (where is_primary),
      count(*) filter (where is_primary and not has_cloud_term),
      count(*) filter (where is_primary and mac_holds_idle),
      count(*) filter (where is_silent and is_primary and not is_displaced)
    into v_agents, v_primary, v_no_term, v_mac_holding, v_silent
    from cloud;

  -- Enrollments that read active while their executor does not (a seat mismatch).
  select count(*) into v_not_active
    from atum_private.cloud_enrollments e
    left join atum.matrix_executors x on x.id = e.executor
    where e.kind = 'cloud' and e.state = 'active' and (x.id is null or x.state in ('revoking', 'revoked'));

  -- Takeovers and terms in the last 24 hours, per agent, from the term log.
  select coalesce(max(t.takeovers), 0), count(*) filter (where t.takeovers > 3),
      coalesce(sum(t.takeovers), 0), coalesce(sum(t.terms), 0)
    into v_takeover_max, v_takeover_over, v_takeover_total, v_terms
    from (select l.agent, count(*) filter (where l.takeover) as takeovers, count(*) as terms
      from atum_private.matrix_lease_term_log l
      where l.started_at > v_now - interval '24 hours' group by l.agent) t;

  -- Messages: a Matrix message that reached a cloud agent's queue and nobody has taken for five
  -- minutes (the rule-1 metric), a taken item past the 30-minute turn limit, and a dispatched
  -- turn whose deadline passed in the last hour without completing. Older rows are history.
  select count(*) filter (where q.state = 'queued' and q.enqueued_at < v_now - interval '5 minutes'),
      count(*) filter (where q.state = 'taken' and q.taken_at < v_now - interval '35 minutes')
    into v_queued, v_taken
    from atum_private.cloud_agent_queue q
    where q.source = 'matrix' and q.state in ('queued', 'taken') and q.enqueued_at > v_now - interval '24 hours';
  select count(*) into v_stuck from atum.matrix_invocations i
    where i.state = 'dispatched' and i.expires_at < v_now and i.expires_at > v_now - interval '1 hour';

  select count(*) filter (where o.outcome = 'uncertain' and o.settled_at > v_now - interval '1 hour'),
      count(*) filter (where o.outcome = 'uncertain'),
      count(*) filter (where o.outcome = 'answered'),
      count(*) filter (where o.outcome = 'failed')
    into v_uncertain_1h, v_uncertain_24h, v_answered_24h, v_failed_24h
    from atum_private.cloud_invocation_outcomes o where o.settled_at > v_now - interval '24 hours';

  select coalesce(sum(d.denials) filter (where d.last_at > v_now - interval '1 hour'), 0),
      coalesce(sum(d.denials), 0),
      coalesce(sum(d.denials) filter (where d.reason = 'budget_exhausted'), 0),
      coalesce(sum(d.denials) filter (where d.reason = 'trial_expired'), 0),
      coalesce(sum(d.denials) filter (where d.reason = 'entitlement_required'), 0)
    into v_denied_1h, v_denied_24h, v_denied_budget, v_denied_trial, v_denied_entitlement
    from atum_private.cloud_admission_denial_log d where d.last_at > v_now - interval '24 hours';

  -- Lease refusals the platform itself recorded in the last five minutes, by closed reason.
  select coalesce(sum(c.n), 0), coalesce(jsonb_object_agg(c.reason, c.n), '{}'::jsonb)
    into v_refused, v_refused_reasons
    from (select pr.reason, count(*)::integer as n from atum_private.cloud_presence pr
      where pr.outcome = 'refused' and pr.seen_at > v_now - interval '5 minutes' group by pr.reason) c;

  -- Hygiene counts the cleanup scripts (deploy/platform-db/r7) check and verify.
  select count(*) into v_mode_orphans from atum.matrix_agents m
    where m.answering_mode = 'cloud'
      and not exists (select 1 from atum_private.matrix_execution_policies p where p.agent = m.principal and p.owner = m.owner)
      and not exists (select 1 from atum_private.cloud_enrollments e where e.agent = m.principal and e.owner = m.owner
        and e.kind = 'cloud' and e.state not in ('revoking', 'revoked'));
  select count(*) into v_policy_backed from atum.matrix_agents m
    where m.answering_mode = 'cloud'
      and exists (select 1 from atum_private.matrix_execution_policies p where p.agent = m.principal and p.owner = m.owner);
  select count(*) into v_open_expired from atum.matrix_invocations i
    where i.state in ('claimed', 'dispatched') and i.expires_at < v_now;
  select count(*) into v_revisions from atum_private.cloud_runtime_revisions r where r.active;

  return jsonb_build_object(
    'profile', 'atum.cloud-health/1',
    'at', floor(extract(epoch from v_now) * 1000)::bigint,
    'cloud', jsonb_build_object(
      'agents', v_agents,
      'primary', v_primary,
      'no_term', v_no_term,
      'mac_holding', v_mac_holding,
      'presence_silent', v_silent,
      'enrollment_executor_mismatch', v_not_active,
      'terms_24h', v_terms,
      'takeovers_24h_total', v_takeover_total,
      'takeovers_24h_max', v_takeover_max,
      'agents_over_3_takeovers_24h', v_takeover_over),
    'turns', jsonb_build_object(
      'unanswered_queued_5m', v_queued,
      'taken_over_35m', v_taken,
      'stuck_dispatched_1h', v_stuck,
      'uncertain_1h', v_uncertain_1h,
      'uncertain_24h', v_uncertain_24h,
      'answered_24h', v_answered_24h,
      'failed_24h', v_failed_24h),
    'admission', jsonb_build_object(
      'denied_1h', v_denied_1h,
      'denied_24h', v_denied_24h,
      'budget_exhausted_24h', v_denied_budget,
      'trial_expired_24h', v_denied_trial,
      'entitlement_required_24h', v_denied_entitlement),
    'refusals', jsonb_build_object(
      'lease_refused_5m', v_refused,
      'lease_refused_5m_by_reason', v_refused_reasons),
    'hygiene', jsonb_build_object(
      'cloud_mode_without_enrollment', v_mode_orphans,
      'cloud_mode_policy_backed', v_policy_backed,
      'open_expired_invocations', v_open_expired,
      'active_runtime_revisions', v_revisions));
end $$;

comment on function atum.cloud_health() is
  'Read-only counts for the cloud alarms (reliability program R7). Counts only: no identifier, room, name or content. Definitions: docs/operations/cloud-health.md.';
revoke all on function atum.cloud_health()
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;
grant usage on schema atum to ledger_monitor;
grant execute on function atum.cloud_health() to ledger_monitor;

commit;
