-- Rollback for 0635_contacts_personal_v1.sql (REQ-CONTACT-MANAGEMENT-01 Wave P1).
-- Removes only 0635's contacts_erase_principal(p) hook from account_deletion_erase_principal,
-- verifies the hook removal is exact and leaves the guest_contacts marker intact, and then
-- drops 0635's RPCs, helpers, trigger, and tables.
begin;
set local lock_timeout = '5s';

do $$
declare
  body text;
  restored text;
  call_line text := E'\n perform atum_private.contacts_erase_principal(p);';
  call_bare text := 'perform atum_private.contacts_erase_principal(p);';
  marker text := 'delete from atum_private.guest_contacts where owner=p;';
begin
  body := pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure);
  if length(body) - length(replace(body, call_line, '')) <> length(call_line) then
    raise exception '0635 rollback refused: contacts_erase_principal hook drift in account_deletion_erase_principal';
  end if;
  restored := replace(body, call_line, '');
  if position(call_bare in restored) > 0 then
    raise exception '0635 rollback refused: residual contacts_erase_principal reference remains';
  end if;
  if length(restored) - length(replace(restored, marker, '')) <> length(marker) then
    raise exception '0635 rollback refused: guest_contacts marker drift after removal';
  end if;
  execute restored;
end $$;

drop function atum.contact_list(uuid);
drop function atum.contact_read(uuid, uuid);
drop function atum.contact_save(uuid, bigint, text, text, text, text, text);
drop function atum.contact_update(uuid, uuid, bigint, jsonb, text);
drop function atum.contact_remove(uuid, uuid, bigint);

drop trigger personal_contacts_guard_update on atum_private.personal_contacts;
drop function atum_private.contacts_guard_update();
drop function atum_private.contacts_erase_principal(uuid);
drop function atum_private.contacts_row_json(atum_private.personal_contacts);
drop function atum_private.contacts_rate_limit(uuid, boolean);
drop function atum_private.contacts_sanitize_text(text, text);
drop function atum_private.contacts_iso_utc(timestamptz);

drop table atum_private.personal_contacts;
drop table atum_private.personal_contact_books;

notify pgrst, 'reload schema';
commit;
