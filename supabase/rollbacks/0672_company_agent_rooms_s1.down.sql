-- Paired rollback for 0672_company_agent_rooms_s1.sql
-- Refuses while any multi-room DM room is live/unpurged or while unsettled turns or outstanding
-- DM publications exist (so restoring 0655's single-open-turn-per-agent index cannot fail).
-- Restores every replaced/wrapped/injected function byte-for-byte from
-- atum_private.company_agent_rooms_predecessors.
begin;
set local lock_timeout = '5s';

do $$
begin
  if to_regclass('atum_private.company_agent_rooms') is null
    or to_regclass('atum_private.company_agent_rooms_predecessors') is null then
    raise exception '0672 rollback refused: 0672 is not installed';
  end if;
end $$;

lock table atum_private.company_agent_rooms,
  atum_private.company_agent_room_erasures,
  atum_private.company_turns in access exclusive mode;

do $$
begin
  if exists (select 1 from atum_private.company_agent_rooms where kind = 'dm' and (status <> 'closed' or purged_at is null)) then
    raise exception '0672 rollback refused: active or closing DM rooms exist';
  end if;
  if exists (select 1 from atum_private.company_agent_room_erasures where state <> 'verified_complete') then
    raise exception '0672 rollback refused: unverified DM room erasures remain';
  end if;
  if exists (
    select 1 from atum_private.company_turns where state in ('open','closing')
      or (proof ? 'roomKey' and disposition in ('pending','reply','notice'))
  ) then
    raise exception '0672 rollback refused: unsettled turns or outstanding DM publications exist';
  end if;
end $$;

-- 1. Drop triggers added by 0672.
drop trigger a0_company_rollout_hold_on_workspace on atum_private.company_workspaces;
drop trigger a0_company_s2_policy_rollout_hold_guard on atum_private.company_s2_policy;
drop trigger company_agent_rooms_guard on atum_private.company_agent_rooms;
drop trigger company_agent_rooms_after_change on atum_private.company_agent_rooms;
drop trigger company_agent_room_on_cutover_serving on atum_private.company_runtime_cutovers;
drop trigger a0_company_brain_multi_room_guard on atum_private.company_brain_retrievals;
drop trigger z_company_agent_rooms_on_deletion on atum.principals;
drop trigger z_company_agent_rooms_on_membership_change on atum_private.company_memberships;
drop trigger z_company_agent_rooms_on_workspace_retire on atum_private.company_workspaces;

-- 2. Restore 0655's single-open-turn-per-agent unique index.
drop index atum_private.company_turns_one_open;
create unique index company_turns_one_open
  on atum_private.company_turns(agent) where state = 'open';

-- 3. Restore every modified function byte-for-byte from the predecessor ledger.
do $$
declare r record; v_now text;
begin
  if (select count(*) from atum_private.company_agent_rooms_predecessors) <> 14 then
    raise exception '0672 rollback refused: predecessor ledger incomplete';
  end if;
  for r in select * from atum_private.company_agent_rooms_predecessors order by signature loop
    select md5(p.prosrc) into v_now from pg_proc p where p.oid = to_regprocedure(r.signature);
    if v_now is distinct from r.installed_md5 then
      raise exception '0672 rollback refused: % changed after 0672', r.signature;
    end if;
    execute r.ddl;
    select md5(p.prosrc) into v_now from pg_proc p where p.oid = to_regprocedure(r.signature);
    if v_now is distinct from r.body_md5 or pg_get_functiondef(to_regprocedure(r.signature)) is distinct from r.ddl then
      raise exception '0672 rollback failed: % was not restored', r.signature;
    end if;
  end loop;
  for r in select * from atum_private.company_agent_rooms_predecessors where copy_signature is not null order by signature loop
    execute 'drop function ' || r.copy_signature;
  end loop;
end $$;

-- 4. Drop additive column on account_deletion_scopes.
alter table atum_private.account_deletion_scopes drop column if exists agent_rooms;

-- 5. Drop all 0672 functions, then tables.
drop function
  atum_private.company_rollout_principal_held(uuid),
  atum_private.company_rollout_company_held(uuid),
  atum_private.company_rollout_is_held(uuid,uuid),
  atum_private.company_rollout_hold_on_workspace(),
  atum_private.company_s2_policy_rollout_hold_guard(),
  atum_private.company_turns_close_room(uuid,text,text),
  atum_private.company_agent_room_manifest_bump(uuid,uuid),
  atum_private.company_agent_rooms_guard(),
  atum_private.company_agent_rooms_after_change(),
  atum_private.company_agent_room_seed_default(uuid,uuid),
  atum_private.company_agent_room_on_cutover_serving(),
  atum_private.company_multi_room_eligible(uuid,uuid),
  atum_private.company_agent_room_incarnation(uuid,uuid,bigint),
  atum_private.company_agent_room_profile_digest(uuid,uuid,uuid),
  atum.company_agent_room_claim_pending(uuid,uuid,uuid),
  atum.company_agent_room_bind_pending(uuid,uuid,text,jsonb),
  atum.company_agent_room_recover(uuid,uuid,text,text[],jsonb),
  atum.company_agent_room_complete_open(uuid,uuid,text,jsonb),
  atum.company_agent_room_quarantine(uuid,text),
  atum.company_agent_room_bot_left(uuid,jsonb),
  atum_private.company_agent_room_manifest_json(uuid,uuid,bigint),
  atum.company_agent_room_manifest(text),
  atum.host_company_room_manifest(uuid,uuid,text,uuid,uuid,bigint),
  atum_private.company_s2_allowed_rooms(uuid,text,boolean),
  atum_private.company_s2_health_rooms_valid(uuid,text,text,text[],text[]),
  atum_private.company_brain_multi_room_guard(),
  atum.host_company_brain_turn_retrieval(uuid,uuid,text,uuid,text,jsonb),
  atum_private.company_agent_room_retire_dm(uuid,text),
  atum_private.company_agent_rooms_on_membership_change(),
  atum_private.company_agent_rooms_on_workspace_retire(),
  atum_private.company_agent_rooms_on_deletion(),
  atum_private.account_deletion_agent_room_scheduled_request(uuid,uuid),
  atum.company_agent_room_erasure_claim(text,integer,integer),
  atum.company_agent_room_erasure_complete(uuid,uuid,jsonb);

drop table atum_private.company_agent_room_brain_ctx;
drop table atum_private.company_agent_room_erasures;
drop table atum_private.company_agent_room_ensure_requests;
drop table atum_private.company_agent_room_manifests;
drop table atum_private.company_agent_rooms;
drop table atum_private.company_rollout_holds;
drop table atum_private.company_agent_rooms_predecessors;

notify pgrst, 'reload schema';
commit;
