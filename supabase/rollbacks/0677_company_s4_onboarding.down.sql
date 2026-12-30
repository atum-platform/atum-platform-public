-- Paired rollback for 0677_company_s4_onboarding.sql.
-- Refuses while any owner-DM onboarding intent is pending, failed, claimed, or publishing (so no
-- committed post-watermark create loses its intent or ambiguous-send recovery record).
-- Restores atum_private.company_onboarding_channel_insert() byte-for-byte from
-- atum_private.company_s4_onboarding_predecessors and drops only 0677's objects without CASCADE.
begin;
set local lock_timeout = '5s';

do $guard$
begin
  if pg_catalog.to_regclass('atum_private.company_owner_dm_onboarding_intents') is null
    or pg_catalog.to_regclass('atum_private.company_s4_onboarding_config') is null
    or pg_catalog.to_regclass('atum_private.company_owner_first_run_records') is null
    or pg_catalog.to_regclass('atum_private.company_s4_onboarding_predecessors') is null then
    raise exception '0677 rollback refused: 0677 is not installed';
  end if;
end $guard$;

lock table
  atum_private.company_s4_onboarding_config,
  atum_private.company_owner_dm_onboarding_intents,
  atum_private.company_owner_first_run_records,
  atum_private.company_s4_onboarding_predecessors
in access exclusive mode;

do $rows$
begin
  if exists (
    select 1 from atum_private.company_owner_dm_onboarding_intents
    where state in ('pending', 'failed', 'claimed', 'publishing')
  ) then
    raise exception '0677 rollback refused: active or publishing owner DM onboarding intents exist';
  end if;
end $rows$;

-- 1. Drop triggers added by 0677.
drop trigger z_company_owner_dm_onboarding_on_workspace_retire on atum_private.company_workspaces;
drop trigger z_company_owner_dm_onboarding_on_bot_disable on atum_private.company_ai_agents;
drop trigger a0_company_owner_dm_onboarding_guard on atum_private.company_owner_dm_onboarding_intents;

-- 2. Restore modified predecessor function(s) byte-for-byte.
do $restore$
declare
  r record;
  v_now text;
begin
  if (select pg_catalog.count(*) from atum_private.company_s4_onboarding_predecessors) <> 1 then
    raise exception '0677 rollback refused: predecessor ledger incomplete';
  end if;
  for r in select * from atum_private.company_s4_onboarding_predecessors order by signature loop
    select pg_catalog.md5(p.prosrc) into v_now
      from pg_catalog.pg_proc p where p.oid = pg_catalog.to_regprocedure(r.signature);
    if v_now is distinct from r.installed_md5 then
      raise exception '0677 rollback refused: % changed after 0677', r.signature;
    end if;
    execute r.ddl;
    select pg_catalog.md5(p.prosrc) into v_now
      from pg_catalog.pg_proc p where p.oid = pg_catalog.to_regprocedure(r.signature);
    if v_now is distinct from r.body_md5
      or pg_catalog.pg_get_functiondef(pg_catalog.to_regprocedure(r.signature)) is distinct from r.ddl then
      raise exception '0677 rollback failed: % was not restored', r.signature;
    end if;
  end loop;
end $restore$;

-- 3. Drop all 0677 functions, then tables.
drop function
  atum.company_owner_dm_onboarding_controller(uuid, text, text, jsonb),
  atum.company_owner_dm_onboarding_retry(uuid, uuid, uuid),
  atum.company_owner_dm_onboarding_status(uuid, uuid),
  atum.company_owner_dm_onboarding_release(uuid, uuid, text, text),
  atum.company_owner_dm_onboarding_complete(uuid, uuid, text, text, text, text, text, boolean),
  atum.company_owner_dm_onboarding_mark_publishing(uuid, uuid, uuid, text, text, text, text[]),
  atum.company_owner_dm_onboarding_claim(text, integer, integer, uuid, uuid),
  atum.company_s4_onboarding_reconcile(integer, uuid),
  atum.company_s4_onboarding_rollout_set(boolean, text, timestamptz),
  atum_private.company_owner_dm_onboarding_on_workspace_retire(),
  atum_private.company_owner_dm_onboarding_on_bot_disable(),
  atum_private.company_owner_dm_onboarding_guard(),
  atum_private.company_s4_enqueue_owner_dm_intent(uuid, uuid),
  atum_private.company_s4_owner_matrix_user(uuid, uuid),
  atum_private.company_s4_wallet_available(uuid),
  atum_private.company_s4_onboarding_eligible_create(uuid),
  atum_private.company_s4_ts(timestamptz);

drop table atum_private.company_owner_first_run_records;
drop table atum_private.company_owner_dm_onboarding_intents;
drop table atum_private.company_s4_onboarding_config;
drop table atum_private.company_s4_onboarding_predecessors;

notify pgrst, 'reload schema';
commit;
