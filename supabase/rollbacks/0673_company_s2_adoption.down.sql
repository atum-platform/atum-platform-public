-- Paired rollback for 0673_company_s2_adoption.sql
-- Refuses while any adoption is in-flight (`freezing`, `drained`, `switching`), or while
-- adopted companies hold active incarnation rows without matching company_private_cos_pairs
-- (preventing broken FKs on company_agent_rooms).
-- Restores every replaced/wrapped/injected function byte-for-byte from
-- atum_private.company_s2_adoption_predecessors.
begin;
set local lock_timeout = '5s';

do $$
begin
  if to_regclass('atum_private.company_s2_adoptions') is null
    or to_regclass('atum_private.company_s2_adoption_predecessors') is null then
    raise exception '0673 rollback refused: 0673 is not installed';
  end if;
end $$;

lock table atum_private.company_s2_adoptions,
  atum_private.company_s2_adoption_pair_retirements,
  atum_private.company_agent_room_incarnations,
  atum_private.company_agent_rooms in access exclusive mode;

do $$
begin
  if exists (
    select 1 from atum_private.company_s2_adoptions
    where state in ('freezing', 'drained', 'switching', 'adopted', 'repair_required')
  ) then
    raise exception '0673 rollback refused: active or adopted S2 adoptions exist';
  end if;
  if exists (
    select 1 from atum_private.company_agent_rooms rm
    where rm.kind = 'dm'
      and not exists (
        select 1 from atum_private.company_private_cos_pairs p
        where p.company = rm.company and p.member = rm.member
          and p.membership_incarnation = rm.membership_incarnation
      )
  ) then
    raise exception '0673 rollback refused: DM rooms exist without legacy company_private_cos_pairs rows';
  end if;
end $$;

-- 1. Drop triggers added by 0673.
drop trigger company_s2_profile_on_erasure on atum_private.company_agent_room_erasures;
drop trigger company_s2_profile_on_workspace on atum_private.company_workspaces;
drop trigger company_s2_profile_on_deletion on atum.principals;
drop trigger company_s2_profile_on_departure on atum_private.company_memberships;
drop trigger b_company_funding_policy_on_workspace_create on atum_private.company_workspaces;
drop trigger a0_company_s2_adoption_hold_guard on atum_private.company_s2_adoptions;
drop trigger a0_company_s2_adoption_freeze_pilot on atum_private.s2_company_turn_receipts;
drop trigger a0_company_s2_adoption_freeze_turns on atum_private.company_turns;
drop trigger a0_company_s2_adoption_freeze_pair_jobs on atum_private.company_private_cos_identity_jobs;
drop trigger a0_company_s2_adoption_freeze_pair_bindings on atum_private.company_private_cos_bindings;
drop trigger a0_company_s2_adoption_freeze_pairs on atum_private.company_private_cos_pairs;
drop trigger a0_company_s2_adoption_freeze_runs on atum_private.company_ai_runs;
drop trigger a0_company_s2_adoption_freeze_leases on atum_private.company_ai_leases;
drop trigger a0_company_s2_adoption_freeze_greetings on atum_private.company_private_cos_greetings;
drop trigger a0_company_s2_adoption_freeze_welcomes on atum_private.company_onboarding_welcomes;
drop trigger a0_company_s2_adoption_freeze_outbox on atum_private.company_ai_outbox_commits;

-- 2. Restore 0672's legacy FK on company_agent_rooms (when 0672 is installed).
do $$
begin
  if to_regclass('atum_private.company_agent_rooms') is not null
    and not exists (
      select 1 from pg_constraint c
      where c.conrelid = 'atum_private.company_agent_rooms'::regclass
        and c.contype = 'f'
        and c.confrelid = 'atum_private.company_private_cos_pairs'::regclass
    ) then
    alter table atum_private.company_agent_rooms
      add constraint company_agent_rooms_company_member_membership_incarnation_fkey
      foreign key (company, member, membership_incarnation)
      references atum_private.company_private_cos_pairs(company, member, membership_incarnation);
  end if;
end $$;

-- 3. Restore every modified function byte-for-byte from the predecessor ledger.
do $$
declare r record; v_now text;
begin
  if (select count(*) from atum_private.company_s2_adoption_predecessors) <> 15 then
    raise exception '0673 rollback refused: predecessor ledger incomplete';
  end if;
  for r in select * from atum_private.company_s2_adoption_predecessors order by signature loop
    select md5(p.prosrc) into v_now from pg_proc p where p.oid = to_regprocedure(r.signature);
    if v_now is distinct from r.installed_md5 then
      raise exception '0673 rollback refused: % changed after 0673', r.signature;
    end if;
    execute r.ddl;
    select md5(p.prosrc) into v_now from pg_proc p where p.oid = to_regprocedure(r.signature);
    if v_now is distinct from r.body_md5 or pg_get_functiondef(to_regprocedure(r.signature)) is distinct from r.ddl then
      raise exception '0673 rollback failed: % was not restored', r.signature;
    end if;
  end loop;
  for r in select * from atum_private.company_s2_adoption_predecessors where copy_signature is not null order by signature loop
    execute 'drop function ' || r.copy_signature;
  end loop;
end $$;

-- 4. Drop all 0673 functions, then tables.
drop function
  atum_private.company_s2_rollout_held(uuid,uuid),
  atum_private.company_s2_company_adopted(uuid),
  atum_private.company_s2_legacy_frozen(uuid),
  atum_private.company_s2_legacy_member_frozen(uuid,uuid),
  atum_private.company_s2_host_capacity_status(uuid,uuid,uuid),
  atum_private.company_funding_policy_initialize(uuid,boolean),
  atum_private.company_funding_policy_on_workspace_create(),
  atum_private.company_s2_retire_one_pair(uuid,uuid),
  atum_private.company_s2_adoption_profile_cleanup(),
  atum_private.company_s2_adoption_hold_guard(),
  atum_private.company_s2_adoption_freeze_guard(),
  atum_private.company_s2_adoption_detect_mode(uuid,uuid),
  atum_private.company_s2_adoption_blockers(uuid,uuid,uuid,text,uuid,uuid,text),
  atum_private.company_s2_adoption_drain_blockers(uuid,uuid),
  atum_private.company_s2_adoption_view(atum_private.company_s2_adoptions),
  atum_private.company_s2_adoption_append_history(jsonb,text,text,text,text),
  atum.company_s2_adoption_controller(uuid,text,text,jsonb),
  atum.company_s2_adoption_controller_verify(uuid,text),
  atum.company_s2_host_capacity_set(uuid,uuid,integer),
  atum.company_s2_adoption_funding_initialize(uuid),
  atum.company_s2_adoption_status(uuid,uuid),
  atum.company_s2_adoption_plan(uuid,uuid,jsonb),
  atum.company_s2_adoption_freeze(uuid,uuid),
  atum.company_s2_adoption_drain(uuid,uuid),
  atum.company_s2_adoption_begin_switch(uuid,uuid),
  atum.company_s2_adoption_commit_switch(uuid,uuid,jsonb),
  atum.company_s2_adoption_abort(uuid,uuid,text,jsonb),
  atum.company_s2_adoption_fence_repair(uuid,uuid,text,text),
  atum.company_s2_adoption_retire_pairs(uuid,uuid);

drop table atum_private.company_s2_adoption_pair_retirements;
drop table atum_private.company_s2_adoptions;
drop table atum_private.company_agent_room_incarnations;
drop table atum_private.company_s2_host_capacities;
drop table atum_private.company_s2_funding_defaults;
drop table atum_private.company_s2_adoption_predecessors;

notify pgrst, 'reload schema';
commit;
