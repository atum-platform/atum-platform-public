begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(8);

-- Real pg_cron has the table; the credential-free harness stubs it (rolled back with this transaction).
-- Only create the stub when the table is missing: CREATE TABLE IF NOT EXISTS still needs CREATE on
-- schema cron, which the test role lacks where pg_cron is real (CI integration).
do $$
begin
  if to_regclass('cron.job_run_details') is null then
    create table cron.job_run_details(
      runid bigint primary key, jobid bigint, command text, status text,
      start_time timestamptz, end_time timestamptz);
  end if;
end $$;
delete from cron.job_run_details;

select is((select count(*)::int from cron.job where jobname='atum-cron-run-history-retention'),1,'one retention job is scheduled');
select is((select schedule from cron.job where jobname='atum-cron-run-history-retention'),'35 * * * *','it runs hourly at :35');

-- 25,000 expired rows, 3 fresh rows, 2 rows still running (end_time null, started long ago).
-- Explicit run ids: hosted pg_cron's runid sequence is not usable by the test role (review P2).
insert into cron.job_run_details(runid,jobid,command,status,start_time,end_time)
  select g,1,'x','succeeded',now()-interval '8 days',now()-interval '8 days' from generate_series(1,25000) g;
insert into cron.job_run_details(runid,jobid,command,status,start_time,end_time) values
  (25001,1,'x','succeeded',now()-interval '6 days',now()-interval '6 days'),
  (25002,1,'x','failed',now()-interval '1 hour',now()-interval '1 hour'),
  (25003,1,'x','succeeded',now(),now()),
  (25004,1,'x','running',now()-interval '9 days',null),
  (25005,1,'x','running',now(),null);

create function pg_temp.run_job() returns void language plpgsql as $$
declare v_cmd text;
begin
  select command into v_cmd from cron.job where jobname='atum-cron-run-history-retention';
  execute v_cmd;
end $$;

select pg_temp.run_job();
select is((select count(*)::int from cron.job_run_details where end_time < now()-interval '7 days'),5000,
  'one run deletes at most 20000 expired rows');
select pg_temp.run_job();
select is((select count(*)::int from cron.job_run_details where end_time < now()-interval '7 days'),0,'the next run drains the rest');
select is((select count(*)::int from cron.job_run_details),5,'fresh and unfinished rows are kept');
select is((select count(*)::int from cron.job_run_details where end_time is null),2,'a running job is never deleted');
select pg_temp.run_job();
select is((select count(*)::int from cron.job_run_details),5,'a repeat run with nothing expired is a no-op');
select is((select command from cron.job where jobname='atum-cron-run-history-retention') ~ 'limit 20000',true,'the delete is bounded');

select * from finish();
rollback;
