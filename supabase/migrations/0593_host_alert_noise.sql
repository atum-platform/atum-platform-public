-- 0593: fewer, actionable operator host-alert emails. Additive: 0460's pending/sent functions stay
-- as they are, so a Lambda that is not yet redeployed keeps working; the monitor moves to the grouped pair.
--
-- Why (12-02, 14 days of host_alerts): 1,284 diagnostics_unavailable rows, median time to resolve 2 min, 90%
-- under 3.5 min, yet every one was emailed (50 emails on 12-01, 2,010 occurrences), and an alert that had
-- already RESOLVED was still emailed at the next 24 h window. Billing "page_required" rows were never resolved.
--
--   1. only UNRESOLVED alerts that have stayed open for their grace period are emailed;
--   2. one email per code (the agents that raised it listed together), not one per agent;
--   3. a per-code policy: grace, and notify=false for informational codes (rows stay in host_alerts);
--   4. a planned-maintenance quiet window, fail-open, max 12 h, set by the operator;
--   5. billing page rows resolve themselves when their condition clears (a trigger on rows the gateway
--      already writes, so atum_gateway_billing needs no new grant).
begin;

alter table atum_private.host_alert_monitor_config
 add column grace_seconds integer not null default 900 check(grace_seconds between 0 and 86400),
 add column quiet_until timestamptz;

create table atum_private.host_alert_code_policy (
 code text primary key check(code ~ '^[a-z][a-z0-9_]{0,63}$'),
 notify boolean not null default true,
 grace_seconds integer check(grace_seconds between 0 and 86400),
 reason text not null
);
alter table atum_private.host_alert_code_policy enable row level security;
revoke all on atum_private.host_alert_code_policy from public,anon,authenticated,service_role,ledger_monitor;
-- A code without a row is emailed after the config default grace: new codes are never silently dropped.
insert into atum_private.host_alert_code_policy(code,notify,grace_seconds,reason) values
 ('diagnostics_unavailable',true,1800,'unreadable readiness sample; self-heals in minutes (14 d: median 2 min, p90 3.5 min)'),
 ('credential_expired',true,3600,'host keeps the episode open 30 min after recovery by design, so a shorter grace would email every recovered blip'),
 ('supervisor_dependency_unavailable',true,1800,'host cannot reach a dependency; transient unless it persists'),
 ('binding_dependency_unavailable',true,1800,'binding read failed; transient unless it persists'),
 ('account_preparation_unavailable',true,1800,'account preparation retried by the host; transient unless it persists'),
 ('sync_outage',true,1800,'agent lost its Matrix connection; transient unless it persists'),
 ('drive_unavailable',true,1800,'Drive mount unavailable; transient unless it persists'),
 ('owner_backup_failed',true,21600,'tier-2 backup retries on the next cycle; actionable only after hours'),
 ('runtime_recovery',false,null,'informational: the host is backing off and restarting the runtime itself; a persistent loop raises parked_restart_loop')
on conflict(code) do nothing;

-- One monitor run: unresolved, past grace, not in a quiet window, not already delivered, not inside the
-- per-(agent,code) cooldown, grouped by code. batch_size now limits CODES per run.
create function atum.host_alert_monitor_pending_grouped() returns setof jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
 with c as (select * from atum_private.host_alert_monitor_config),
 due as (
   select a.agent,a.code,a.since
   from atum_private.host_alerts a cross join c
   left join atum_private.host_alert_code_policy p on p.code=a.code
   where not a.resolved
   and coalesce(p.notify,true)
   -- fail-open: a quiet_until more than 12 h ahead is a typo and silences nothing
   and (c.quiet_until is null or c.quiet_until<=clock_timestamp() or c.quiet_until>clock_timestamp()+interval '12 hours')
   and a.since<=clock_timestamp()-make_interval(secs=>coalesce(p.grace_seconds,c.grace_seconds))
   and not exists (select 1 from atum_private.host_alert_deliveries d
                   where (d.agent,d.code,d.since)=(a.agent,a.code,a.since))
   and not exists (select 1 from atum_private.host_alert_deliveries d
                   where d.agent=a.agent and d.code=a.code
                   and d.sent_at>clock_timestamp()-make_interval(secs=>c.window_seconds))
 ),
 grouped as (
   select code,min(since) as since,count(distinct agent) as agent_count,
          jsonb_agg(jsonb_build_object('agent',agent,'since',since) order by since,agent) as occurrences
   from due group by code
   order by min(since),code
   limit (select batch_size from c)
 )
 select jsonb_build_object('code',g.code,'since',g.since,'agent_count',g.agent_count,
   'agents',(select jsonb_agg(jsonb_build_object('agent',x.agent,'host',coalesce(l.computer::text,'unknown'),'since',x.since)
                              order by x.since,x.agent)
             from (select d.agent,min(d.since) as since from due d where d.code=g.code group by d.agent) x
             left join atum_private.host_runtime_leases l on l.agent=x.agent),
   'occurrences',g.occurrences)
 from grouped g
$$;

create function atum.host_alert_monitor_sent_grouped(p_code text,p_occurrences jsonb) returns void
language sql security definer set search_path=pg_catalog,pg_temp as $$
 insert into atum_private.host_alert_deliveries(agent,code,since)
 select a.agent,a.code,a.since from atum_private.host_alerts a
 join jsonb_to_recordset(p_occurrences) as o(agent uuid,since timestamptz) on o.agent=a.agent and o.since=a.since
 where a.code=p_code
 on conflict(agent,code,since) do nothing
$$;

-- Planned maintenance (an S2 upgrade or recreate): hold operator emails for N minutes (1..720). Alerts
-- raised meanwhile are not dropped: any still open and past grace when the window ends is emailed then.
-- 0 clears the window. Operator-run (no grant to any API role); returns the new end or null.
create function atum.host_alert_monitor_quiet(p_minutes integer) returns timestamptz
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_until timestamptz;
begin
 if p_minutes is null or p_minutes not between 0 and 720 then raise exception 'quiet_window_invalid'; end if;
 update atum_private.host_alert_monitor_config
  set quiet_until=case when p_minutes=0 then null else clock_timestamp()+make_interval(mins=>p_minutes) end
  returning quiet_until into v_until;
 return v_until;
end $$;

revoke all on function atum.host_alert_monitor_pending_grouped(),atum.host_alert_monitor_sent_grouped(text,jsonb),
 atum.host_alert_monitor_quiet(integer) from public,anon,authenticated,service_role;
grant execute on function atum.host_alert_monitor_pending_grouped(),atum.host_alert_monitor_sent_grouped(text,jsonb)
 to ledger_monitor;

-- Billing pages (0474's hermes_billing_alert) open a host_alerts row and nothing ever closed it. Close it
-- when the condition clears. TG_ARGV[0] is the alert code the trigger owns.
create function atum_private.hermes_billing_alert_recovered() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 update atum_private.host_alerts a set resolved=true,updated_at=clock_timestamp()
 from atum_private.hermes_usage_keys k
 where k.key_hash=new.key_hash and a.agent=k.agent and a.owner=k.payer
 and a.code=tg_argv[0] and not a.resolved;
 return new;
end $$;
revoke all on function atum_private.hermes_billing_alert_recovered() from public,anon,authenticated,service_role;

-- The attestation sweep wrote status 'ok' for the key: policy page recovered.
create trigger hermes_chat_key_policy_recovered after insert or update on atum_private.chat_key_policy_attestations
 for each row when (new.status='ok')
 execute function atum_private.hermes_billing_alert_recovered('hermes_chat_key_policy_page_required');
-- The billing loop only stamps last_polled_at after a tick settled without raising; a failed tick does not.
create trigger hermes_settlement_failure_recovered after update of last_polled_at on atum_private.hermes_usage_keys
 for each row when (new.last_polled_at is distinct from old.last_polled_at)
 execute function atum_private.hermes_billing_alert_recovered('hermes_settlement_failure_page_required');

commit;
