-- Rollback of 0655_unified_s2_company_runtime_u1.sql (plan Rev 4 §7.6, stage "06XX-A applied, no cutover row").
--
-- Refuses while authority or money is unresolved:
--   * any cutover row is `prepared` or later (only `planned` rows may exist; they are dropped with the table).
--     An agent between `prepared` and `session_revoked` is brought back with
--     atum.company_runtime_cutover_abort first; `serving` has no return to the legacy engine; an `aborted_*` row
--     still records the legacy session a pending recovery needs;
--   * any turn is unsettled (`open` or `closing`): its hold has exactly one settlement owner, the turn's finish;
--   * any recorded Matrix session is not `revoked`.
-- Then it restores the sweep job's command, removes the triggers it added to existing tables, restores every
-- wrapped or amended function from its stored definition BYTE FOR BYTE (verified by MD5 against the body pinned at
-- apply time, and refused if the installed body has drifted since), and drops every 0655 object.
--
-- Not dropped: atum_private.s2_company_turn_receipts.daily_budget_micro_protons. It is held 0564's additive column
-- (identical definition), 0579's board_execution_fund writes it, and on a lineage where 0564 has since been applied
-- it is 0564's own. Dropping it could not be told apart from undoing 0564.
begin;
set local lock_timeout = '5s';

do $$
begin
  if to_regclass('atum_private.company_runtime_cutovers') is null
    or to_regclass('atum_private.company_s2_predecessors') is null then
    raise exception '0655 rollback refused: 0655 is not installed';
  end if;
end $$;

lock table atum_private.company_s2_policy, atum_private.company_runtime_cutovers, atum_private.company_turns,
  atum_private.company_turn_calls, atum_private.company_s2_matrix_sessions in access exclusive mode;

do $$
begin
  if exists (select 1 from atum_private.company_runtime_cutovers where state <> 'planned') then
    raise exception '0655 rollback refused: a cutover is prepared or later';
  end if;
  if exists (select 1 from atum_private.company_turns where state in ('open', 'closing')) then
    raise exception '0655 rollback refused: a turn is unsettled';
  end if;
  if exists (select 1 from atum_private.company_s2_matrix_sessions where state <> 'revoked') then
    raise exception '0655 rollback refused: a company Matrix session is not revoked';
  end if;
end $$;

-- 1. The every-minute job goes back to the Work sweep alone.
do $$
declare v_job bigint;
begin
  if to_regclass('cron.job') is not null and to_regprocedure('cron.schedule(text,text,text)') is not null then
    select jobid into v_job from cron.job where jobname = 'atum-company-work-runs' limit 1;
    if v_job is not null then perform cron.unschedule(v_job); end if;
    perform cron.schedule('atum-company-work-runs', '* * * * *', 'select atum.company_work_runs_sweep()');
  end if;
end $$;

-- 2. Triggers 0655 added (on existing tables and on its own).
drop trigger company_turns_on_change on atum_private.company_funding_policy;
drop trigger company_turns_on_change on atum_private.hermes_payer_stops;
drop trigger company_turns_on_change on atum_private.company_ai_agents;
drop trigger company_turns_on_change on atum_private.company_memberships;
drop trigger company_turns_on_change on atum_private.company_private_cos_pairs;
drop trigger company_turns_on_change on atum_private.company_workspaces;
drop trigger company_turns_on_change on atum_private.company_s2_policy;
drop trigger company_turns_on_change on atum_private.company_runtime_cutovers;
drop trigger company_s2_policy_guard on atum_private.company_s2_policy;
drop trigger company_s2_friends_refuse on atum_private.audience_state;
drop trigger company_s2_friends_refuse on atum_private.guest_contacts;
drop trigger company_s2_friends_refuse on atum_private.agent_public_access;

-- 3. Predecessors, byte for byte. `create or replace` keeps each function's OID, owner and ACL.
do $$
declare r record; v_now text;
begin
  if (select count(*) from atum_private.company_s2_predecessors) <> 14 then
    raise exception '0655 rollback refused: predecessor ledger incomplete';
  end if;
  for r in select * from atum_private.company_s2_predecessors order by signature loop
    select md5(p.prosrc) into v_now from pg_proc p where p.oid = to_regprocedure(r.signature);
    if v_now is distinct from r.installed_md5 then
      raise exception '0655 rollback refused: % changed after 0655', r.signature;
    end if;
    execute r.ddl;
    select md5(p.prosrc) into v_now from pg_proc p where p.oid = to_regprocedure(r.signature);
    if v_now is distinct from r.body_md5 or pg_get_functiondef(to_regprocedure(r.signature)) is distinct from r.ddl then
      raise exception '0655 rollback failed: % was not restored', r.signature;
    end if;
  end loop;
  for r in select * from atum_private.company_s2_predecessors where copy_signature is not null order by signature loop
    execute 'drop function ' || r.copy_signature;
  end loop;
end $$;

-- 4. Every 0655 function, then every 0655 table.
do $$
declare f record;
begin
  for f in select p.oid::regprocedure::text as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
      where n.nspname in ('atum', 'atum_private') and (p.proname like 'company\_s2\_%' or p.proname like 'company\_turn%'
        or p.proname like 'company\_cutover\_%' or p.proname like 'company\_runtime\_cutover\_%')
      order by 1 loop
    execute 'drop function ' || f.sig;
  end loop;
end $$;

drop table atum_private.company_turn_calls;
drop table atum_private.company_turns;
drop table atum_private.company_turn_notice_lines;
drop table atum_private.company_s2_health;
drop table atum_private.company_s2_matrix_sessions;
drop table atum_private.company_runtime_cutovers;
drop table atum_private.company_s2_release;
drop table atum_private.company_s2_policy;
drop table atum_private.company_s2_markers;
drop table atum_private.company_s2_model_aliases;
drop table atum_private.company_s2_predecessors;

notify pgrst, 'reload schema';
commit;
