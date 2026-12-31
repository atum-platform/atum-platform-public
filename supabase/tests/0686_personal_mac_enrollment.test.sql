begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(103);
select ok((select relrowsecurity from pg_class where oid='atum_private.personal_mac_registrations'::regclass)
  and not exists(select from pg_policy where polrelid='atum_private.personal_mac_registrations'::regclass),
  'registration has RLS and no client policies');
select ok(not has_table_privilege(r,'atum_private.personal_mac_registrations','SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
  and not has_any_column_privilege(r,'atum_private.personal_mac_registrations','SELECT,INSERT,UPDATE,REFERENCES'),
  r||' has no direct pin or transition access')
  from unnest(array['public','anon','authenticated','service_role','atum_drive_ingress','ledger_service']) r;
select is(has_function_privilege(r,'atum_private.'||f,'EXECUTE'),r='service_role' and worker,r||' access to '||f)
from unnest(array['public','anon','authenticated','service_role','atum_drive_ingress','ledger_service']) r,
  (values
    ('personal_mac_executor_guard()',false),
    ('personal_mac_publisher_cleared()',false),
    ('personal_mac_lock(uuid,uuid)',false),
    ('personal_mac_pins(uuid,uuid,uuid,uuid,text,text)',false),
    ('personal_mac_enroll(uuid,uuid,uuid,uuid,text)',false),
    ('personal_mac_initialize(uuid,uuid,uuid,uuid,text)',false),
    ('personal_mac_renew(uuid,uuid,uuid,uuid,text)',false),
    ('personal_mac_finish(uuid,uuid,uuid,text,timestamptz)',false),
    ('personal_mac_withdraw(uuid,uuid,uuid)',false),
    ('personal_mac_authority_pre_0686(uuid,uuid,text)',false),
    ('personal_mac_authority(uuid,uuid,text)',false),
    ('agent_home_publication_lease_pre_0686(uuid,text,uuid,integer)',false),
    ('personal_mac_publication_valid(uuid,uuid,uuid,text,boolean,uuid,text,uuid,text)',false),
    ('personal_mac_publisher(uuid,uuid,uuid,text,text,uuid)',true),
    ('personal_mac_publication_current(uuid,text,uuid,uuid,text,text)',true),
    ('personal_mac_publication_lease(uuid,text,uuid,integer,uuid,text,text)',true)
  ) fns(f,worker);
select * from finish();
rollback;
