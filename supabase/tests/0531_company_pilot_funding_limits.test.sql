begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(11);
\ir fixtures/0467_company_host.seed.sql
create temp table policy_request as select gen_random_uuid() id;
select lives_ok(format('select atum.company_funding_configure(%L,%L,%L,true,100,625,625)',
 current_setting('d0.owner'),current_setting('d0.company'),(select id from policy_request)), 'admin configures all caps through one RPC');
select is((select company_daily_limit_micro_protons from atum_private.company_funding_policy where company=current_setting('d0.company')::uuid),625::bigint,'daily company cap persisted');
select lives_ok(format('select atum.company_funding_configure(%L,%L,%L,true,100,625,625)',
 current_setting('d0.owner'),current_setting('d0.company'),(select id from policy_request)), 'same request is replayable');
select throws_ok(format('select atum.company_funding_configure(%L,%L,%L,true,100,626,625)',
 current_setting('d0.owner'),current_setting('d0.company'),(select id from policy_request)), 'PT409','matrix_request_conflict','changed cap cannot replay');
select throws_ok(format('select atum.company_funding_configure(%L,%L,%L,true,100,625,625)',
 current_setting('d0.member'),current_setting('d0.company'),gen_random_uuid()), 'P0001','matrix_denied','member cannot configure spending');
select lives_ok(format('select atum.company_funding_configure(%L,%L,%L,true,100)',
 current_setting('d0.owner'),current_setting('d0.company'),gen_random_uuid()), 'old five-argument callers remain supported');
select is((select company_daily_limit_micro_protons from atum_private.company_funding_policy where company=current_setting('d0.company')::uuid),625::bigint,'omitted caps retain limits');
select throws_ok(format('select atum.company_funding_configure(%L,%L,%L,true,100,0,625)',
 current_setting('d0.owner'),current_setting('d0.company'),gen_random_uuid()), 'P0001','matrix_invalid','zero cap is rejected');
select ok(not has_function_privilege('authenticated','atum.company_funding_configure(uuid,uuid,uuid,boolean,bigint,bigint,bigint)','execute'),'daily limits remain service-only');
select ok(has_function_privilege('service_role','atum.company_funding_configure(uuid,uuid,uuid,boolean,bigint)','execute')
 and has_function_privilege('service_role','atum.company_funding_configure(uuid,uuid,uuid,boolean,bigint,bigint,bigint)','execute'),
 'both exact signatures retain service execution');
select ok(not exists(select 1 from pg_proc p cross join lateral aclexplode(p.proacl) a
 where p.oid in ('atum.company_funding_configure(uuid,uuid,uuid,boolean,bigint)'::regprocedure,
 'atum.company_funding_configure(uuid,uuid,uuid,boolean,bigint,bigint,bigint)'::regprocedure)
 and a.privilege_type='EXECUTE' and a.grantee in (0,'anon'::regrole,'authenticated'::regrole)),
 'neither signature exposes execution to public or client roles');
select * from finish();
rollback;
