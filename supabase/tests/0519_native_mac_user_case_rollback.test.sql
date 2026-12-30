\set ON_ERROR_STOP on
-- Run only against a disposable test database. No route data is modified.
create extension if not exists pgtap with schema extensions;
set search_path=public,extensions;
select plan(6);
create temporary table case_before as select pg_get_functiondef('atum.device_ssh_enroll(uuid,jsonb)'::regprocedure) body,
 (select conbin::text from pg_constraint where conrelid='atum_private.device_services'::regclass and conname='device_services_ssh_complete') constraint_body,
 (select proacl::text from pg_proc where oid='atum.device_ssh_enroll(uuid,jsonb)'::regprocedure) acl;
\ir ../rollbacks/0519_native_mac_user_case.down.sql
select ok(position('[a-z_][a-z0-9_-]{0,31}' in pg_get_functiondef('atum.device_ssh_enroll(uuid,jsonb)'::regprocedure))>0,'rollback restores predecessor function grammar');
select ok(position('[a-z_][a-z0-9_-]{0,31}' in (select pg_get_constraintdef(oid) from pg_constraint where conrelid='atum_private.device_services'::regclass and conname='device_services_ssh_complete'))>0,'rollback restores predecessor constraint grammar');
select is((select proacl::text from pg_proc where oid='atum.device_ssh_enroll(uuid,jsonb)'::regprocedure),(select acl from case_before),'rollback preserves execute grants');
\ir ../migrations/0519_native_mac_user_case.sql
select is(pg_get_functiondef('atum.device_ssh_enroll(uuid,jsonb)'::regprocedure),(select body from case_before),'reapply restores exact function');
select is((select conbin::text from pg_constraint where conrelid='atum_private.device_services'::regclass and conname='device_services_ssh_complete'),(select constraint_body from case_before),'reapply restores exact constraint');
select is((select proacl::text from pg_proc where oid='atum.device_ssh_enroll(uuid,jsonb)'::regprocedure),(select acl from case_before),'reapply preserves execute grants');
select * from finish();
