-- 0417: bounded retention for pg_cron's own run history (cost row COST-CRON-PRUNE).
--
-- Why: pg_cron appends one cron.job_run_details row per job run and never deletes any. Production
-- runs four every-minute jobs and two every-five-minute jobs (atum-specialist-turns, -cloud-watchdog,
-- -agent-home-failover, -cloud-admission-expiry; -agent-hire-renewals, -agent-seat-renewals), about
-- 6,384 rows a day. Read-only production measurement on 2026-11-07: 222,137 rows, 40 MB, oldest
-- 2026-08-17, with 178,962 rows older than 7 days. Nothing in the code reads the table; the runbooks
-- read it by hand to confirm that one job ran in the last hours (atum-cloud-health-retention,
-- atum-cloud-watchdog failures), so a week of history is more than any check needs.
--
-- What: the native pg_cron pattern (Supabase "Scheduling Maintenance" docs): a pg_cron job that deletes
-- old cron.job_run_details rows. No function, no table, no new privilege: PUBLIC already holds
-- SELECT and DELETE on that table (hosted Supabase grant, see docs/operations/2026-10-17-a8-activation.md),
-- so the job runs as its owner without any grant from us. It is hourly (at :35, beside :15 and :25) and
-- bounded to 20,000 rows a run, picked by primary key, so the first runs drain the 179k backlog in
-- about nine hours and a steady run deletes the ~270 rows an hour that age out. A running job has
-- end_time null and is never matched.
--
-- Retention: 7 days. Failed runs older than that carry no other information: the failing jobs are
-- also visible in the cloud health read and the monitor alarms (R7), which do not use this table.
--
-- Rollback: supabase/rollbacks/0417_cron_run_history_retention.down.sql unschedules the job. The rows
-- already deleted are not restorable, which only shortens scheduler history.
-- Sits one above 0416 (reserved for the Google pin lane). The I1A lock migration_max is 0417.

do $$
declare v_job bigint;
begin
  -- Both the scheduler and its tables must exist: a CI step stubs cron.schedule without them.
  if to_regclass('cron.job') is not null and to_regprocedure('cron.schedule(text,text,text)') is not null then
    select jobid into v_job from cron.job where jobname = 'atum-cron-run-history-retention' limit 1;
    if v_job is not null then perform cron.unschedule(v_job); end if;
    perform cron.schedule(
      'atum-cron-run-history-retention',
      '35 * * * *',
      $job$delete from cron.job_run_details
        where runid in (
          select runid from cron.job_run_details
          where end_time < now() - interval '7 days'
          order by runid
          limit 20000)$job$
    );
  end if;
end $$;
