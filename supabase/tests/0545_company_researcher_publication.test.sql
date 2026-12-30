begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(5);
-- The billing login is created by deploy/gateway/billing-login.sql, not by migrations;
-- PUBLIC is what it would inherit from, so assert PUBLIC has no execute.
select ok(not exists(select 1 from pg_proc p, aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
  where p.oid='atum_private.company_archive_immutable()'::regprocedure and a.grantee=0 and a.privilege_type='EXECUTE'),
 'PUBLIC has no archive trigger execute, so the billing login inherits none');
select ok(not exists(select 1 from pg_trigger where tgfoid='atum_private.company_archive_immutable()'::regprocedure and tgenabled='D'),
 'archive immutability triggers remain enabled');
select ok(not exists(select 1 from atum_private.company_agent_listings where offer_id='05440000-0000-4000-8000-000000000001'),
 'fake company offer removed');
select ok(not exists(select 1 from atum_private.company_agent_listings where live),
 'reviewed publication remains dark');
select ok(not exists(select 1 from atum_private.company_hire_policy where enabled),
 'publication does not enable any company');
select * from finish();
rollback;
