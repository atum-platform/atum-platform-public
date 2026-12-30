-- Standard (behavior-only) rollback for 0640_contact_auto_connect_on_invite_v1.sql (Wave W1 / Migration C).
-- Plan: plan-contacts-discovery-and-reachability-v1-20261213.md (§4.5, §12).
--
-- Drops ONLY the 4 behavior functions:
--   - atum.contact_invitation_peek(uuid, text)
--   - atum.contact_invitation_accept_connect(uuid, text, boolean, text)
--   - atum.contact_keep(uuid, uuid, bigint, text)
--   - atum_private.contacts_auto_add_pair(uuid, uuid)
--
-- Preserves the entire provenance & never-resurrect data layer intact so re-applying 0640
-- never converts invite-origin rows to 'manual' and never loses removal markers:
--   - atum_private.personal_contacts.origin column & check constraint
--   - widened atum_private.personal_contacts.updated_via check constraint
--   - atum_private.contacts_guard_update() origin fence
--   - atum_private.personal_contact_removals table & triggers
--   - atum_private.contacts_erase_principal(uuid) marker erasure
--
-- Refuses if:
--   1. Active Migration R (0641+) reach behavior RPCs are installed (§12 down order: R before C before P);
--   2. Any of the 4 behavior functions is already absent.
--
-- For irreversible provenance data removal (only when zero invite rows, zero server-written rows,
-- zero removal markers, and no Migration R exist), run:
--   supabase/rollbacks/0640_contact_auto_connect_on_invite_v1.data-drop.sql
begin;
set local lock_timeout = '5s';

do $guard$
begin
  -- Enforce §12 down order: R before C before P.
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
  ) then
    raise exception '0640 rollback refused: migration R behavior must be rolled back before C';
  end if;

  if to_regprocedure('atum.contact_invitation_peek(uuid,text)') is null
     or to_regprocedure('atum.contact_invitation_accept_connect(uuid,text,boolean,text)') is null
     or to_regprocedure('atum.contact_keep(uuid,uuid,bigint,text)') is null
     or to_regprocedure('atum_private.contacts_auto_add_pair(uuid,uuid)') is null then
    raise exception '0640 rollback refused: behavior functions are not all installed';
  end if;
end $guard$;

drop function atum.contact_invitation_peek(uuid, text);
drop function atum.contact_invitation_accept_connect(uuid, text, boolean, text);
drop function atum.contact_keep(uuid, uuid, bigint, text);
drop function atum_private.contacts_auto_add_pair(uuid, uuid);

notify pgrst, 'reload schema';
commit;
