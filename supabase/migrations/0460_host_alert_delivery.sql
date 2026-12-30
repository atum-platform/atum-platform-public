-- 0460: host alert delivery state for the ops monitor (additive; after 0458 host bridge alerts).
begin;
create table atum_private.host_alert_monitor_config (
 singleton boolean primary key default true check(singleton),
 window_seconds integer not null default 900 check(window_seconds between 300 and 86400),
 batch_size integer not null default 3 check(batch_size between 1 and 3)
);
insert into atum_private.host_alert_monitor_config(singleton) values(true);
create table atum_private.host_alert_deliveries (
 agent uuid not null, code text not null, since timestamptz not null,
 sent_at timestamptz not null default clock_timestamp(),
 primary key(agent,code,since),
 foreign key(agent,code,since) references atum_private.host_alerts(agent,code,since) on delete cascade
);
create index host_alert_deliveries_recent on atum_private.host_alert_deliveries(agent,code,sent_at desc);
alter table atum_private.host_alert_monitor_config enable row level security;
alter table atum_private.host_alert_deliveries enable row level security;
revoke all on atum_private.host_alert_monitor_config,atum_private.host_alert_deliveries from public,anon,authenticated,service_role,ledger_monitor;

-- One session lock across read/send/ack (never a transaction across external I/O).
-- A database connection closing on process death releases it automatically.
create function atum.host_alert_monitor_lock() returns boolean
language sql security definer set search_path=pg_catalog,pg_temp as $$
 select pg_try_advisory_lock(746130922816521::bigint)
$$;
create function atum.host_alert_monitor_pending() returns setof jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
 with pending as (
   select a.agent,a.code,min(a.since) as since,jsonb_agg(a.since order by a.since) as occurrences
   from atum_private.host_alerts a
   where not exists (select 1 from atum_private.host_alert_deliveries d
                     where (d.agent,d.code,d.since)=(a.agent,a.code,a.since))
   and not exists (select 1 from atum_private.host_alert_deliveries d
                   cross join atum_private.host_alert_monitor_config c
                   where d.agent=a.agent and d.code=a.code
                   and d.sent_at>clock_timestamp()-make_interval(secs=>c.window_seconds))
   group by a.agent,a.code
   order by min(a.since),a.agent,a.code
   limit (select batch_size from atum_private.host_alert_monitor_config)
 )
 select jsonb_build_object('agent',p.agent,'code',p.code,'since',p.since,
                          'host',coalesce(l.computer::text,'unknown'),'occurrences',p.occurrences)
 from pending p left join atum_private.host_runtime_leases l on l.agent=p.agent
$$;
create function atum.host_alert_monitor_sent(p_agent uuid,p_code text,p_occurrences jsonb) returns void
language sql security definer set search_path=pg_catalog,pg_temp as $$
 insert into atum_private.host_alert_deliveries(agent,code,since)
 select a.agent,a.code,a.since from atum_private.host_alerts a
 where a.agent=p_agent and a.code=p_code
 and a.since in (select value::timestamptz from jsonb_array_elements_text(p_occurrences))
 on conflict(agent,code,since) do nothing
$$;
revoke all on function atum.host_alert_monitor_lock(),atum.host_alert_monitor_pending(),atum.host_alert_monitor_sent(uuid,text,jsonb) from public,anon,authenticated,service_role;
grant execute on function atum.host_alert_monitor_lock(),atum.host_alert_monitor_pending(),atum.host_alert_monitor_sent(uuid,text,jsonb) to ledger_monitor;
commit;
