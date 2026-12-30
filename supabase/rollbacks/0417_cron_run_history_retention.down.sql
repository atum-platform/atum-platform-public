-- Rollback of 0417: unschedule the run-history retention. Deleted history is not restored.
-- A repeated rollback is a no-op.
begin;
set local lock_timeout = '5s';
do $$
begin
  if to_regclass('cron.job') is not null and to_regprocedure('cron.unschedule(bigint)') is not null then
    perform cron.unschedule(j.jobid) from cron.job j where j.jobname = 'atum-cron-run-history-retention';
  end if;
end $$;
commit;
