-- 0666: State-backed host-alert gating, truthful placement host lookup, burst coalescing,
-- and bounded orphan hygiene for healthy Hermes S2 agents.
--
-- Root causes (2026-12-20 incident audits):
--   1. `credential_expired` is raised on every routine host runtime recycle / restart and held
--      open 30 minutes post-recovery by design, yet 0593 left it `notify = true` with a 3600s
--      age-only grace, causing recurring false pages 1 hour after self-healed restarts.
--   2. `atum.host_alert_monitor_pending_grouped()` (0593) joined `atum_private.host_runtime_leases`
--      (a 20s sleep/stop exclusion lease deleted on release) for the `host` field, so healthy
--      running agents almost always rendered `host=unknown`.
--   3. Grouping was strictly per 5-minute Lambda run with no burst settle window, splitting a
--      single 17-second multi-agent incident across adjacent runs ("agents=1", then "agents=4").
--   4. Paging checked only alert age (`since <= now - grace`), never verifying whether an S2
--      Hermes agent is healthy right now via 0615/0665 credential-backed `agent_service_status`.
--
-- Contract preservation:
--   - `atum.host_alert_monitor_pending_grouped()` keeps its exact signature, SECURITY DEFINER,
--     `search_path = pg_catalog, pg_temp`, `ledger_monitor`-only EXECUTE ACL, and JSONB shape
--     (`code`, `since`, `agent_count`, `agents[{agent,host,since}]`, `occurrences[{agent,since}]`)
--     so the deployed `atum-monitor` Lambda needs zero changes.
--   - Billing, backup, start-block, operator-only infrastructure, critical-down, and unknown/new
--     alert codes default to `suppress_when_working = false` (fail-open: always page past grace).
--   - Zero client-facing grants or policies; `atum_private.*` tables and helpers stay private.

begin;
set local lock_timeout = '5s';

do $$
begin
  if (select md5(prosrc) from pg_proc
       where oid = 'atum.host_alert_monitor_pending_grouped()'::regprocedure)
     is distinct from 'cee25cff6c914cb0723be2cbb43aba13' then
    raise exception '0666 predecessor drift: atum.host_alert_monitor_pending_grouped()';
  end if;
end $$;

-- Per-code state-gating flag. Default FALSE (fail-open): billing, backup, start-block,
-- operator-only infrastructure, critical-down, and unknown/future codes are NEVER suppressed
-- by `agent_service_status`.
alter table atum_private.host_alert_code_policy
  add column if not exists suppress_when_working boolean not null default false;

-- 1. Stop `credential_expired` false pages immediately while preserving rows in host_alerts.
insert into atum_private.host_alert_code_policy(code, notify, grace_seconds, suppress_when_working, reason)
values (
  'credential_expired',
  false,
  3600,
  true,
  'host recycles runtime routinely and holds episode 30m post-recovery; lasting failure surfaces via server_down'
)
on conflict (code) do update
  set notify = false,
      suppress_when_working = true,
      reason = excluded.reason;

-- Mark runtime liveness/recovery codes tracked by 0615/0665 credential-backed liveness as
-- `suppress_when_working = true` (preserving any existing grace_seconds/notify overrides).
-- Billing/backup/infra/start-block codes (`owner_backup_failed`, `drive_unavailable`,
-- `runtime_image_required`, `payment_authority_closure_unconfirmed`, `chat_key_policy_*`,
-- `wallet_*`, `hermes_*_page_required`, etc.) stay `suppress_when_working = false`.
insert into atum_private.host_alert_code_policy(code, notify, grace_seconds, suppress_when_working, reason) values
  ('runtime_recovery', false, null, true,
   'informational: the host is backing off and restarting the runtime itself; a persistent loop raises parked_restart_loop'),
  ('diagnostics_unavailable', true, 1800, true,
   'unreadable readiness sample; self-heals in minutes and is suppressed when agent_service_status is working'),
  ('supervisor_dependency_unavailable', true, 1800, true,
   'host cannot reach a dependency; transient unless it persists and agent_service_status is not working'),
  ('binding_dependency_unavailable', true, 1800, true,
   'binding read failed; transient unless it persists and agent_service_status is not working'),
  ('account_preparation_unavailable', true, 1800, true,
   'account preparation retried by the host; suppressed once agent_service_status is working'),
  ('runtime_fenced', true, null, true,
   'stale-generation host fence; suppressed once current generation agent_service_status is working'),
  ('runtime_attention', true, null, true,
   'non-fatal readiness attention item; suppressed when agent_service_status is working')
on conflict (code) do update
  set suppress_when_working = true;

-- Partial index for sparse unresolved alerts queried by grouped delivery and orphan hygiene.
create index if not exists host_alerts_unresolved_code_since_idx
  on atum_private.host_alerts (code, since, agent)
  where not resolved;

-- Safe, fail-open wrapper around 0615/0665 `atum.agent_service_status(owner, agent)` for S2
-- Hermes agents only. Returns the state string (`working`, `server_down`, `refused`), or NULL
-- for non-Hermes agents or when authorization/eligibility raises (e.g. company owner, suspended
-- human owner, retired/non-cloud agent) so one ineligible row can never abort monitor delivery
-- or silently suppress an alert.
create function atum_private.host_alert_agent_service_state(p_owner uuid, p_agent uuid) returns text
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_state text;
begin
  if not exists (
    select 1
      from atum_private.agent_runtime r
      where r.agent = p_agent
        and r.owner = p_owner
        and r.runtime = 'hermes'
  ) then
    return null;
  end if;

  select atum.agent_service_status(p_owner, p_agent)->>'state' into v_state;
  return v_state;
exception when raise_exception then
  return null;
end $$;

revoke all on function atum_private.host_alert_agent_service_state(uuid, uuid)
  from public, anon, authenticated, service_role, ledger_monitor, ledger_service, atum_drive_ingress;

-- Grouped operator host-alert pending query (backward-compatible JSONB shape for atum-monitor):
--   1. Respects `notify = false` (including `credential_expired`) and fail-open quiet window.
--   2. Suppresses `suppress_when_working = true` runtime liveness/recovery codes when the S2
--      Hermes agent's current credential-backed `agent_service_status` is `'working'`.
--      Billing, backup, start-block, operator-only infrastructure, critical-down, and unknown
--      codes have `suppress_when_working = false` and ALWAYS page past grace.
--   3. Coalesces multi-agent incidents across 5-minute run boundaries: once at least one
--      eligible alert for a code is past grace (`since <= now - grace`), includes all eligible
--      alerts of that same code raised within a bounded 15-minute burst window of the latest
--      strictly-due alert for that code (no chaining through non-due alerts).
--   4. Resolves `host` truthfully from `atum_private.agent_runtime.computer` with fallback to
--      `atum_private.host_runtime_leases.computer`, then `'unknown'`.
create or replace function atum.host_alert_monitor_pending_grouped() returns setof jsonb
language sql security definer set search_path = pg_catalog, pg_temp as $$
 with now_ctx as materialized (
   select clock_timestamp() as v_now
 ),
 c as (
   select cfg.window_seconds, cfg.batch_size, cfg.grace_seconds, cfg.quiet_until, n.v_now
   from atum_private.host_alert_monitor_config cfg
   cross join now_ctx n
 ),
 candidates as materialized (
   select
     a.agent,
     a.owner,
     a.code,
     a.since,
     coalesce(p.grace_seconds, c.grace_seconds) as grace_seconds,
     coalesce(p.suppress_when_working, false) as suppress_when_working
   from atum_private.host_alerts a
   cross join c
   left join atum_private.host_alert_code_policy p on p.code = a.code
   where not a.resolved
     and coalesce(p.notify, true)
     -- fail-open: a quiet_until more than 12 h ahead is a typo and silences nothing
     and (c.quiet_until is null or c.quiet_until <= c.v_now or c.quiet_until > c.v_now + interval '12 hours')
     and a.since <= c.v_now
     and not exists (
       select 1 from atum_private.host_alert_deliveries d
       where (d.agent, d.code, d.since) = (a.agent, a.code, a.since)
     )
     and not exists (
       select 1 from atum_private.host_alert_deliveries d
       where d.agent = a.agent and d.code = a.code
         and d.sent_at > c.v_now - make_interval(secs => c.window_seconds)
     )
 ),
 codes_with_raw_due as (
   select distinct cand.code
   from candidates cand
   cross join now_ctx n
   where cand.since <= n.v_now - make_interval(secs => cand.grace_seconds)
 ),
 checked_agents as materialized (
   select
     ca.owner,
     ca.agent,
     atum_private.host_alert_agent_service_state(ca.owner, ca.agent) as service_state
   from (
     select distinct cand.owner, cand.agent
     from candidates cand
     join codes_with_raw_due rd on rd.code = cand.code
     where cand.suppress_when_working
   ) ca
 ),
 eligible as materialized (
   select
     cand.agent,
     cand.code,
     cand.since,
     cand.grace_seconds
   from candidates cand
   join codes_with_raw_due rd on rd.code = cand.code
   left join checked_agents chk
     on cand.suppress_when_working
    and chk.owner = cand.owner
    and chk.agent = cand.agent
   where not cand.suppress_when_working
      or coalesce(chk.service_state, '') <> 'working'
 ),
 due_seed as (
   select
     e.code,
     max(e.since) as max_due_since
   from eligible e
   cross join now_ctx n
   where e.since <= n.v_now - make_interval(secs => e.grace_seconds)
   group by e.code
 ),
 due as (
   select
     e.agent,
     e.code,
     e.since
   from eligible e
   join due_seed s on s.code = e.code
   where e.since <= s.max_due_since + interval '15 minutes'
 ),
 grouped as (
   select
     code,
     min(since) as since,
     count(distinct agent) as agent_count,
     jsonb_agg(jsonb_build_object('agent', agent, 'since', since) order by since, agent) as occurrences
   from due
   group by code
   order by min(since), code
   limit (select batch_size from c)
 )
 select jsonb_build_object(
   'code', g.code,
   'since', g.since,
   'agent_count', g.agent_count,
   'agents', (
     select jsonb_agg(
       jsonb_build_object(
         'agent', x.agent,
         'host', coalesce(r.computer::text, l.computer::text, 'unknown'),
         'since', x.since
       )
       order by x.since, x.agent
     )
     from (
       select d.agent, min(d.since) as since
       from due d
       where d.code = g.code
       group by d.agent
     ) x
     left join atum_private.agent_runtime r on r.agent = x.agent
     left join atum_private.host_runtime_leases l on l.agent = x.agent
   ),
   'occurrences', g.occurrences
 )
 from grouped g
$$;

revoke all on function atum.host_alert_monitor_pending_grouped()
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;
grant execute on function atum.host_alert_monitor_pending_grouped() to ledger_monitor;

-- Bounded orphan hygiene: monotonically resolves stale (`since <= now - p_min_age`, default 24h)
-- `suppress_when_working = true` liveness/recovery rows ONLY when the Hermes S2 agent currently
-- has positive credential-backed liveness proof (active unexpired epoch-matched runtime
-- credential, NOT startup grace alone, AND `agent_service_status = 'working'`). Rows stay in
-- `atum_private.host_alerts` for audit; billing/backup/infra/start-block/critical-down codes
-- are never touched.
create function atum_private.host_alert_resolve_working_orphans(
  p_min_age interval default interval '24 hours',
  p_batch integer default 100
) returns integer
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_now timestamptz := clock_timestamp();
  v_resolved integer;
begin
  if p_min_age is null or p_min_age < interval '1 hour'
     or p_batch is null or p_batch not between 1 and 500 then
    raise exception 'invalid_request' using errcode = '22023';
  end if;

  with orphans as (
    select a.agent, a.code, a.since, c.expires_at
      from atum_private.host_alerts a
      join atum_private.host_alert_code_policy p
        on p.code = a.code and p.suppress_when_working
      join atum_private.agent_runtime r
        on r.agent = a.agent and r.owner = a.owner
       and r.runtime = 'hermes' and r.state = 'active' and r.desired = 'running'
      join atum_private.agent_runtime_credentials c
        on c.agent = r.agent
       and c.computer = r.computer
       and c.incarnation = r.incarnation
       and c.generation = r.generation
       and c.audience = r.audience
       and c.expires_at > v_now
      where not a.resolved
        and a.since <= v_now - p_min_age
        and atum_private.host_alert_agent_service_state(a.owner, a.agent) = 'working'
      order by a.since, a.agent, a.code
      limit p_batch
      -- Status can wait on an owner lock and then return working on startup grace.
      -- Lock the proof too so a concurrent revocation or epoch change cannot leave
      -- us relying on the statement's earlier snapshot. Skip busy rows until next run.
      for update of a skip locked
      for share of r, c skip locked
  )
  update atum_private.host_alerts a
     set resolved = true,
         updated_at = clock_timestamp()
    from orphans o
    where (a.agent, a.code, a.since) = (o.agent, o.code, o.since)
      and o.expires_at > clock_timestamp();

  get diagnostics v_resolved = row_count;
  return v_resolved;
end $$;

revoke all on function atum_private.host_alert_resolve_working_orphans(interval, integer)
  from public, anon, authenticated, service_role, ledger_monitor, ledger_service, atum_drive_ingress;

do $$
declare
  v_job bigint;
begin
  -- Both the scheduler and its job table must exist: a CI step stubs cron.schedule without cron.job.
  if to_regclass('cron.job') is not null and to_regprocedure('cron.schedule(text,text,text)') is not null then
    select jobid into v_job from cron.job where jobname = 'atum-host-alert-working-orphans' limit 1;
    if v_job is not null then perform cron.unschedule(v_job); end if;
    perform cron.schedule(
      'atum-host-alert-working-orphans',
      '17 4 * * *',
      'select atum_private.host_alert_resolve_working_orphans()'
    );
  end if;
end $$;

commit;
