-- Separate provenance & carry data-drop script for 0643_contacts_agent_reach_v1.sql (Wave W2 / Migration R).
-- Plan: plan-contacts-discovery-and-reachability-v1-20261213.md (§6.3 rule 10, §11 R-42, §12).
--
-- Removes the data layer retained by 0643_contacts_agent_reach_v1.down.sql:
--   - guest_contacts_source_guard trigger & function + agent_contacts_add_carry helper
--   - guest_contacts.(source, reach_closed_month) columns & constraint
--   - agent_public_access.(contacts_reach, contact_monthly_micro_usd,
--     contacts_monthly_budget_micro_usd, contacts_carry_month, contacts_carry_micro_usd)
--     columns & constraints
--
-- Acquires ACCESS EXCLUSIVE locks on atum_private.guest_contacts and
-- atum_private.agent_public_access first so no concurrent write can race with the drop.
-- Refuses if:
--   1. Standard behavior-only down has not been run yet (0643 behavior RPCs or removal trigger present);
--   2. 0643 data layer is absent or guest_contacts_source_guard drifted;
--   3. ANY row in atum_private.guest_contacts has source = 'contacts' (enabled or disabled);
--   4. ANY row in atum_private.agent_public_access holds a carry for the current UTC month (§6.3 rule 10).
begin;
set local lock_timeout = '5s';

do $guard$
declare
  v_month date := date_trunc('month', clock_timestamp() at time zone 'UTC')::date;
  v_guard_md5 text;
  v_reach_rows bigint;
  v_carry_rows bigint;
  c_0643_guard_md5 constant text := '1fed5ce03d3542cb7cfec501f4cbf08a';
begin
  if to_regclass('atum_private.guest_contacts') is null
     or to_regclass('atum_private.agent_public_access') is null
     or not exists (
       select 1
         from pg_catalog.pg_attribute
        where attrelid = 'atum_private.guest_contacts'::regclass
          and attname = 'source'
          and not attisdropped
     )
     or not exists (
       select 1
         from pg_catalog.pg_attribute
        where attrelid = 'atum_private.agent_public_access'::regclass
          and attname = 'contacts_reach'
          and not attisdropped
     ) then
    raise exception '0643 data-drop refused: 0643 data layer is absent';
  end if;

  lock table atum_private.guest_contacts in access exclusive mode;
  lock table atum_private.agent_public_access in access exclusive mode;

  -- Must run standard behavior-only down before dropping provenance & carry data.
  if to_regprocedure('atum.contact_reach_bind(uuid,uuid,text)') is not null
     or to_regprocedure('atum.contact_reach_unbind(uuid,uuid,text)') is not null
     or to_regprocedure('atum.agent_contact_block(uuid,uuid,text,boolean)') is not null
     or to_regprocedure('atum.public_agent_start_context(uuid,text,text,text,text)') is not null
     or to_regprocedure('atum_private.contacts_close_reach_on_remove()') is not null
     or to_regprocedure('atum_private.contacts_reach_s10_prelock(uuid)') is not null then
    raise exception '0643 data-drop refused: run standard behavior down before dropping provenance data';
  end if;

  select md5(prosrc) into v_guard_md5
    from pg_catalog.pg_proc
   where oid = to_regprocedure('atum_private.guest_contacts_source_guard()');
  if v_guard_md5 is distinct from c_0643_guard_md5 then
    raise exception '0643 data-drop refused: function drift on atum_private.guest_contacts_source_guard() (expected %, got %)',
      c_0643_guard_md5, coalesce(v_guard_md5, '<missing>');
  end if;

  -- Refuse while ANY source = 'contacts' row exists (§12).
  select count(*) into v_reach_rows
    from atum_private.guest_contacts
   where source = 'contacts';
  if v_reach_rows > 0 then
    raise exception '0643 data-drop refused: % contacts-sourced guest_contacts row(s) exist', v_reach_rows;
  end if;

  -- Refuse while ANY policy row holds a carry for the current UTC month (§6.3 rule 10, §11 R-42, §12).
  select count(*) into v_carry_rows
    from atum_private.agent_public_access
   where contacts_carry_month = v_month
     and contacts_carry_micro_usd > 0;
  if v_carry_rows > 0 then
    raise exception '0643 data-drop refused: % policy row(s) hold current-month contacts carry', v_carry_rows;
  end if;
end $guard$;

drop trigger guest_contacts_source_guard on atum_private.guest_contacts;
drop function atum_private.guest_contacts_source_guard();
drop function atum_private.agent_contacts_add_carry(uuid, uuid, date, bigint);

alter table atum_private.guest_contacts
  drop constraint if exists guest_contacts_source_check,
  drop column reach_closed_month,
  drop column source;

alter table atum_private.agent_public_access
  drop constraint if exists agent_public_access_contacts_carry_check,
  drop constraint if exists agent_public_access_contacts_reach_caps_check,
  drop constraint if exists agent_public_access_contacts_budget_check,
  drop constraint if exists agent_public_access_contact_monthly_check,
  drop column contacts_carry_micro_usd,
  drop column contacts_carry_month,
  drop column contacts_monthly_budget_micro_usd,
  drop column contact_monthly_micro_usd,
  drop column contacts_reach;

notify pgrst, 'reload schema';
commit;
