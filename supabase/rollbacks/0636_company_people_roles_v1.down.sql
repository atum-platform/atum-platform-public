-- Rollback for 0636_company_people_roles_v1.sql (REQ-CONTACT-MANAGEMENT-01 Wave P3 Part 1).
-- Removes only 0636's company_descriptions_erase_principal(p) hook from account_deletion_erase_principal,
-- verifies exact restoration with 0635's contacts_erase_principal(p) marker intact, and then drops
-- 0636's RPCs, triggers, helpers, and table.
begin;
set local lock_timeout = '5s';

do $$
declare
  body text;
  restored text;
  call_line text := E'\n perform atum_private.company_descriptions_erase_principal(p);';
  call_bare text := 'perform atum_private.company_descriptions_erase_principal(p);';
  marker text := 'perform atum_private.contacts_erase_principal(p);';
begin
  body := pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure);
  if length(body) - length(replace(body, call_line, '')) <> length(call_line) then
    raise exception '0636 rollback refused: company_descriptions_erase_principal hook drift in account_deletion_erase_principal';
  end if;
  restored := replace(body, call_line, '');
  if position(call_bare in restored) > 0 then
    raise exception '0636 rollback refused: residual company_descriptions_erase_principal reference remains';
  end if;
  if length(restored) - length(replace(restored, marker, '')) <> length(marker) then
    raise exception '0636 rollback refused: contacts_erase_principal marker drift after removal';
  end if;
  execute restored;
end $$;

drop function atum.company_people_roles_read(uuid, uuid);
drop function atum.company_member_description_write(uuid, uuid, text, bigint, jsonb);

drop trigger company_description_member_cleanup on atum_private.company_memberships;
drop function atum_private.company_description_member_cleanup();

drop trigger company_member_descriptions_guard_update on atum_private.company_member_descriptions;
drop function atum_private.company_description_guard_update();

drop function atum_private.company_descriptions_erase_principal(uuid);
drop function atum_private.company_description_json(uuid, text, atum_private.company_member_descriptions);
drop function atum_private.company_description_sanitize_title(text);

drop table atum_private.company_member_descriptions;

notify pgrst, 'reload schema';
commit;
