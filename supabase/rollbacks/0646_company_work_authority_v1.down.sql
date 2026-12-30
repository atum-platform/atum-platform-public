-- Rollback UNIT 1 of 0646_company_work_authority_v1.sql: company Work.
-- Run this first. Unit 2 (the Personal acceptance floor) is rolled back separately by
-- 0646_company_work_personal_floor_v1.down.sql and may stay installed for as long as a Mac still owes a fresh
-- acceptance; its writers reach the company-host predicate through to_regprocedure and keep working without Unit 1.
--
-- Refuses while custody or money is unresolved (§10.1, R4-1):
--   * any designation is not `erased`;
--   * any home has unresolved custody (an obligation row and no confirmed erase receipt for that home). A confirmed
--     seal never satisfies this; superseded rows of a home whose erase is confirmed do;
--   * any Work run is not `settled`.
-- Then it unschedules both jobs, restores the two stale-job bodies and account_deletion_erase_principal byte for
-- byte, and drops every company Work object. It never touches work_routes.
begin;
set local lock_timeout = '5s';

do $$
begin
  if to_regclass('atum_private.company_work_designations') is null then
    raise exception '0646 Unit 1 rollback refused: company Work is not installed';
  end if;
end $$;

lock table atum_private.company_work_designations, atum_private.company_work_cleanup_obligations,
  atum_private.company_work_runs in access exclusive mode;

do $$
begin
  if exists (select 1 from atum_private.company_work_designations where state <> 'erased') then
    raise exception '0646 Unit 1 rollback refused: a designation is not erased';
  end if;
  if exists (select 1 from atum_private.company_work_cleanup_obligations o
      where not exists (select 1 from atum_private.company_work_cleanup_obligations e
        where e.home_id = o.home_id and e.kind = 'erase' and e.state = 'confirmed')) then
    raise exception '0646 Unit 1 rollback refused: a home has unresolved custody (no confirmed erase receipt)';
  end if;
  if exists (select 1 from atum_private.company_work_runs where state <> 'settled') then
    raise exception '0646 Unit 1 rollback refused: a Work run is not settled';
  end if;
end $$;

-- 1. Scheduled jobs.
do $$
begin
  if to_regclass('cron.job') is not null and to_regprocedure('cron.unschedule(bigint)') is not null then
    perform cron.unschedule(j.jobid) from cron.job j
      where j.jobname in ('atum-company-work-runs', 'atum-company-work-retention');
  end if;
end $$;

-- 2. The two generic stale jobs: only this migration's exclusion may differ from the stored predecessor.
do $$
declare
  r record;
  v_body text;
  c_marker constant text := 'order by candidate.created_at';
  c_guard constant text := 'and not exists(select 1 from atum_private.company_work_runs work_run where work_run.hold=candidate.id) ';
begin
  for r in select * from atum_private.company_work_predecessors where name in ('release_stale', 'settle_stale') order by name loop
    v_body := pg_get_functiondef(r.signature::regprocedure);
    if v_body is distinct from replace(r.ddl, c_marker, c_guard || c_marker) then
      raise exception '0646 Unit 1 rollback refused: % changed after 0646; roll the later change back first', r.signature;
    end if;
    execute r.ddl;
    if (select md5(p.prosrc) from pg_proc p where p.oid = r.signature::regprocedure) is distinct from r.body_md5 then
      raise exception '0646 Unit 1 rollback failed: % was not restored byte for byte', r.signature;
    end if;
  end loop;
  if (select count(*) from atum_private.company_work_predecessors where name in ('release_stale', 'settle_stale')) <> 2 then
    raise exception '0646 Unit 1 rollback refused: stale-job predecessors are missing';
  end if;
end $$;

-- 3. S10: remove only this migration's hook; the result must be the stored predecessor exactly.
do $$
declare
  r atum_private.company_work_predecessors;
  v_body text;
  c_line constant text := E'\n perform atum_private.company_work_erase_principal(p);';
begin
  select * into strict r from atum_private.company_work_predecessors where name = 'erase_principal';
  v_body := pg_get_functiondef(r.signature::regprocedure);
  if length(v_body) - length(replace(v_body, c_line, '')) <> length(c_line) then
    raise exception '0646 Unit 1 rollback refused: company_work_erase_principal hook drift in account_deletion_erase_principal';
  end if;
  if replace(v_body, c_line, '') is distinct from r.ddl then
    raise exception '0646 Unit 1 rollback refused: account_deletion_erase_principal changed after 0646; roll the later change back first';
  end if;
  execute r.ddl;
  if (select md5(p.prosrc) from pg_proc p where p.oid = r.signature::regprocedure) is distinct from r.body_md5 then
    raise exception '0646 Unit 1 rollback failed: account_deletion_erase_principal was not restored byte for byte';
  end if;
end $$;

-- 4. Triggers on tables this migration does not own.
drop trigger company_work_membership_changed on atum_private.company_memberships;
drop trigger company_work_project_member_changed on atum_private.company_project_members;
drop trigger company_work_workspace_changed on atum_private.company_workspaces;
drop trigger company_work_device_changed on atum_private.device_services;
drop trigger company_work_phone_changed on atum_private.work_phones;
drop trigger company_work_designation_guard on atum_private.company_work_designations;

-- 5. Functions: every company_work_* function in atum and atum_private, and the two B1 predicates.
do $$
declare
  f record;
begin
  for f in select p.oid::regprocedure as sig
      from pg_proc p join pg_namespace n on n.oid = p.pronamespace
      where (n.nspname in ('atum', 'atum_private') and p.proname like 'company\_work\_%')
        or (n.nspname = 'atum_private' and p.proname in ('work_device_company_host', 'work_project_company_claim'))
      order by (p.prorettype = 'trigger'::regtype) desc, p.oid desc loop
    execute format('drop function %s', f.sig);
  end loop;
  if exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
      where (n.nspname in ('atum', 'atum_private') and p.proname like 'company\_work\_%')
        or (n.nspname = 'atum_private' and p.proname in ('work_device_company_host', 'work_project_company_claim'))) then
    raise exception '0646 Unit 1 rollback failed: a company Work function remains';
  end if;
end $$;

-- 6. Tables. Cleanup obligations are dropped only here, after every home's erase was confirmed above.
drop table atum_private.company_work_requests;
drop table atum_private.company_work_host_nonces;
drop table atum_private.company_work_sync_changes;
drop table atum_private.company_work_host_refs;
drop table atum_private.company_work_model_calls;
drop table atum_private.company_work_runs;
drop table atum_private.company_work_actions;
drop table atum_private.company_work_statements;
drop table atum_private.company_work_designation_events;
drop table atum_private.company_work_designations;
drop table atum_private.company_work_cleanup_obligations;
drop table atum_private.company_work_settings;
drop table atum_private.company_work_predecessors;

notify pgrst, 'reload schema';
commit;
