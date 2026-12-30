-- Seeded only in the harness-owned upgrade database before 0168 is installed.
select set_config('u.owner',atum.matrix_resolve_principal('https://preference-upgrade.test/','upgrade-owner')->>'principal',false);
select set_config('u.agent',atum.matrix_assign_agent(current_setting('u.owner')::uuid,
  'https://preference-upgrade.test/','upgrade-agent','@upgrade-agent:preference-upgrade.test')::text,false);
create temporary table ub as select atum.matrix_executor_begin(current_setting('u.owner')::uuid,
  '16700000-0000-4000-8000-0000000000aa','enroll') r;
select atum.matrix_executor_finish(current_setting('u.owner')::uuid,'16700000-0000-4000-8000-0000000000aa',
  (select (r->>'operationId')::uuid from ub),'Upgrade167',clock_timestamp()+interval '30 minutes');
create table public.preference_upgrade_before as select
  current_setting('u.owner')::uuid owner,current_setting('u.agent')::uuid agent,
  atum.matrix_executor_lease(current_setting('u.owner')::uuid,jsonb_build_object('operation','acquire',
    'executorId','16700000-0000-4000-8000-0000000000aa','protocol',2)) lease;
