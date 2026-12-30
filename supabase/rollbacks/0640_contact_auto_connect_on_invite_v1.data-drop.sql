-- Separate provenance data-drop script for 0640_contact_auto_connect_on_invite_v1.sql (Wave W1 / Migration C).
-- Plan: plan-contacts-discovery-and-reachability-v1-20261213.md (§4.5, §11 C-12, §12).
--
-- Removes the data layer retained by 0640_contact_auto_connect_on_invite_v1.down.sql and
-- restores exact 0635 bodies for atum_private.contacts_guard_update() and
-- atum_private.contacts_erase_principal(uuid).
--
-- Acquires ACCESS EXCLUSIVE locks on atum_private.personal_contacts and
-- atum_private.personal_contact_removals first so no concurrent write can race with the drop.
-- Refuses if:
--   1. Standard behavior-only down has not been run yet (0640 behavior RPCs still present);
--   2. Migration R is installed (active R behavior RPCs OR R provenance/policy columns);
--   3. 0640 data layer is absent or contacts_guard_update / contacts_erase_principal drifted;
--   4. Any row in atum_private.personal_contacts has origin = 'invite';
--   5. Any row in atum_private.personal_contacts has updated_via = 'server';
--   6. Any row exists in atum_private.personal_contact_removals.
begin;
set local lock_timeout = '5s';

do $guard$
declare
  v_guard_md5 text;
  v_erase_md5 text;
  v_invite_rows bigint;
  v_server_rows bigint;
  v_markers bigint;
  c_0640_guard_md5 constant text := '1acb2bef52f3d68a4d8439229d68855e';
  c_0640_erase_md5 constant text := '07c7357ace3abab1c1ce7bbcfa1b8415';
begin
  if to_regclass('atum_private.personal_contacts') is null
     or to_regclass('atum_private.personal_contact_removals') is null
     or not exists (
       select 1
         from pg_catalog.pg_attribute
        where attrelid = 'atum_private.personal_contacts'::regclass
          and attname = 'origin'
          and not attisdropped
     ) then
    raise exception '0640 data-drop refused: 0640 provenance data layer is absent';
  end if;

  lock table atum_private.personal_contacts in access exclusive mode;
  lock table atum_private.personal_contact_removals in access exclusive mode;

  -- Must run standard behavior-only down before dropping provenance data.
  if to_regprocedure('atum.contact_invitation_peek(uuid,text)') is not null
     or to_regprocedure('atum.contact_invitation_accept_connect(uuid,text,boolean,text)') is not null
     or to_regprocedure('atum.contact_keep(uuid,uuid,bigint,text)') is not null
     or to_regprocedure('atum_private.contacts_auto_add_pair(uuid,uuid)') is not null then
    raise exception '0640 data-drop refused: run standard behavior down before dropping provenance data';
  end if;

  -- Refuse while Migration R (behavior OR retained schema) is installed (§4.5, §11 C-12).
  if exists (
    select 1
      from pg_catalog.pg_proc p
      join pg_catalog.pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'atum'
       and p.proname in (
         'contact_reach_bind',
         'contact_reach_unbind',
         'agent_contact_block'
       )
  ) or exists (
    select 1
      from pg_catalog.pg_attribute
     where attrelid = 'atum_private.guest_contacts'::regclass
       and attname in ('source', 'reach_closed_month')
       and not attisdropped
  ) or exists (
    select 1
      from pg_catalog.pg_attribute
     where attrelid = 'atum_private.agent_public_access'::regclass
       and attname in ('contacts_reach', 'contact_monthly_micro_usd', 'contacts_monthly_budget_micro_usd', 'contacts_carry_month', 'contacts_carry_micro_usd')
       and not attisdropped
  ) then
    raise exception '0640 data-drop refused: migration R is installed';
  end if;

  -- Verify exact 0640 installed function bodies before restoring 0635.
  select md5(prosrc) into v_guard_md5
    from pg_catalog.pg_proc
   where oid = to_regprocedure('atum_private.contacts_guard_update()');
  if v_guard_md5 is distinct from c_0640_guard_md5 then
    raise exception '0640 data-drop refused: function drift on atum_private.contacts_guard_update() (expected %, got %)',
      c_0640_guard_md5, coalesce(v_guard_md5, '<missing>');
  end if;

  select md5(prosrc) into v_erase_md5
    from pg_catalog.pg_proc
   where oid = to_regprocedure('atum_private.contacts_erase_principal(uuid)');
  if v_erase_md5 is distinct from c_0640_erase_md5 then
    raise exception '0640 data-drop refused: function drift on atum_private.contacts_erase_principal(uuid) (expected %, got %)',
      c_0640_erase_md5, coalesce(v_erase_md5, '<missing>');
  end if;

  -- Refuse while any invite-origin contact, server-written contact, or removal marker exists (§4.5, §11 C-12).
  select count(*) into v_invite_rows
    from atum_private.personal_contacts
   where origin = 'invite';
  if v_invite_rows > 0 then
    raise exception '0640 data-drop refused: % invite-origin personal_contacts row(s) exist', v_invite_rows;
  end if;

  select count(*) into v_server_rows
    from atum_private.personal_contacts
   where updated_via = 'server';
  if v_server_rows > 0 then
    raise exception '0640 data-drop refused: % server-written personal_contacts row(s) exist', v_server_rows;
  end if;

  select count(*) into v_markers
    from atum_private.personal_contact_removals;
  if v_markers > 0 then
    raise exception '0640 data-drop refused: % personal_contact_removals marker(s) exist', v_markers;
  end if;
end $guard$;

drop trigger personal_contacts_record_removal on atum_private.personal_contacts;
drop trigger personal_contacts_clear_removal_on_manual on atum_private.personal_contacts;
drop function atum_private.contacts_record_removal();
drop function atum_private.contacts_clear_removal_on_manual_save();
drop table atum_private.personal_contact_removals;

-- Restore exact 0635 body for atum_private.contacts_guard_update().
create or replace function atum_private.contacts_guard_update() returns trigger
language plpgsql set search_path = pg_catalog, pg_temp as $$
begin
  if new.id is distinct from old.id
     or new.owner is distinct from old.owner
     or new.subject is distinct from old.subject
     or new.created_at is distinct from old.created_at then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;
  if old.revision >= 9007199254740991 then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;
  new.revision := old.revision + 1;
  new.updated_at := clock_timestamp();
  return new;
end $$;

-- Restore exact 0635 body for atum_private.contacts_erase_principal(uuid).
create or replace function atum_private.contacts_erase_principal(p_principal uuid) returns void
language plpgsql set search_path = pg_catalog, pg_temp as $$
declare
  v_owners uuid[];
  v_bumped uuid[];
begin
  if p_principal is null then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  -- Global lock order (§2.3): no principal lock; lock ONLY existing books FOR UPDATE in
  -- owner-id order (never INSERT books during erasure so concurrent dual-S10 erasures
  -- cannot recreate a deleted owner's book), then delete contacts and bump surviving books.
  select array_agg(o order by o) into v_owners
  from (
    select p_principal as o
    union
    select c.owner as o from atum_private.personal_contacts c where c.subject = p_principal
  ) affected;

  perform 1
  from atum_private.personal_contact_books
  where owner = any(v_owners)
  order by owner
  for update;

  with deleted as (
    delete from atum_private.personal_contacts
    where owner = p_principal or subject = p_principal
    returning owner
  )
  select array_agg(distinct owner order by owner) into v_bumped
  from deleted
  where owner <> p_principal;

  if v_bumped is not null and array_length(v_bumped, 1) > 0 then
    update atum_private.personal_contact_books
    set revision = revision + 1
    where owner = any(v_bumped);
  end if;

  delete from atum_private.personal_contact_books where owner = p_principal;
  delete from atum.rate_limits where bucket like 'contacts:' || p_principal::text || ':%';
end $$;

revoke all on function
  atum_private.contacts_guard_update(),
  atum_private.contacts_erase_principal(uuid)
  from public, anon, authenticated, service_role;

alter table atum_private.personal_contacts
  drop constraint personal_contacts_updated_via_check,
  add constraint personal_contacts_updated_via_check check (updated_via in ('desktop', 'ios'));

alter table atum_private.personal_contacts
  drop constraint if exists personal_contacts_origin_check,
  drop column origin;

-- Verify exact 0635 md5(prosrc) restoration before commit.
do $verify$
declare
  v_pred record;
  v_actual text;
begin
  for v_pred in select * from (values
    ('atum_private.contacts_guard_update()', 'd51603e679f5726e928f1dca095680e5'),
    ('atum_private.contacts_erase_principal(uuid)', '742d66781784f912c83e0ca71373f740')
  ) as t(signature, expected_md5) loop
    select md5(prosrc) into v_actual
      from pg_catalog.pg_proc
     where oid = to_regprocedure(v_pred.signature);
    if v_actual is distinct from v_pred.expected_md5 then
      raise exception '0640 data-drop verification failed on % (expected %, got %)',
        v_pred.signature, v_pred.expected_md5, coalesce(v_actual, '<missing>');
    end if;
  end loop;
end $verify$;

notify pgrst, 'reload schema';
commit;
