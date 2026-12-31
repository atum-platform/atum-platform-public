begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(32);
select ok((select relrowsecurity from pg_class where oid='atum_private.personal_mac_turns'::regclass)
  and not exists(select from pg_policy where polrelid='atum_private.personal_mac_turns'::regclass),
  'turn approvals and receipt slots are private');
select ok(not has_table_privilege(r,'atum_private.personal_mac_turns','SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
  and not has_any_column_privilege(r,'atum_private.personal_mac_turns','SELECT,INSERT,UPDATE,REFERENCES'),
  r||' has no direct receipt privileges')
  from unnest(array['public','anon','authenticated','service_role','atum_drive_ingress','ledger_service']) r;
select is(has_function_privilege(r,'atum_private.'||f,'EXECUTE'),
  r='service_role' and f='personal_mac_check(uuid,uuid,jsonb)',r||' access to '||f)
  from unnest(array['public','anon','authenticated','service_role','atum_drive_ingress','ledger_service']) r,
  unnest(array['personal_mac_authority(uuid,uuid,text)','personal_mac_bind(uuid,uuid,jsonb)',
    'personal_mac_record(uuid,text,text,jsonb)','personal_mac_check(uuid,uuid,jsonb)']) f;
select throws_ok('select atum_private.personal_mac_check(gen_random_uuid(),gen_random_uuid(),null)',
  'P0002','query returned no rows','missing grant cannot open a receipt');
select * from finish();
rollback;
