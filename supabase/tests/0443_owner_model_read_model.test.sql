-- Harness-only suite: it needs the history fixtures that scripts/test-cloud-native.sh
-- creates (ATUM_CLOUD_TEST_ONLY=0443_owner_model_*). The plain CI pgTAP loop has none.
select to_regclass('public.o0_history_shape') is null as o0_harness_absent \gset
\if :o0_harness_absent
select plan(1);
select pass('owner-model O0 suite runs under scripts/test-cloud-native.sh (needs its history fixtures)');
select * from finish();
\quit
\endif
begin isolation level repeatable read;
select no_plan();
select ok(not has_table_privilege('authenticated','atum_private.owner_model_agents','select'),'private membership never client-readable');
select ok(not has_function_privilege('authenticated','atum.owner_model_check()','execute'),'no client check route');
select ok(has_function_privilege('service_role','atum.owner_model_check()','execute'),'operator check available');
select is((select count(*) from cron.job where jobname='atum-owner-model-daily'),1::bigint,'one daily job');
select diag(row_to_json(c)::text) from atum.owner_model_check() c;
select is((select count(*) from atum.owner_model_check() where severity='error'),0::bigint,'seeded bound CoS has no violations');
insert into atum.principals(id,kind) values('44300000-0000-4000-8000-000000000001','human');
select is((select owner_kind from atum_private.owner_model_owners where owner='44300000-0000-4000-8000-000000000001'),'person','human owner projects as person');
insert into atum.principals(id,kind) values('44300000-0000-4000-8000-000000000002','agent');
select ok(exists(select 1 from atum.owner_model_check() where rule_code='I_UNBOUND_PRINCIPAL' and agent_principal='44300000-0000-4000-8000-000000000002'),'unbound principal informational');
select ok(not exists(select 1 from atum.owner_model_check() where agent_principal='44300000-0000-4000-8000-000000000002' and severity='error'),'unbound principal is not runnable');
-- Alias deletion is a concrete injected violation; no existing product function changes.
delete from atum_private.aliases where principal='44300000-0000-4000-8000-000000000001';
select ok(exists(select 1 from atum.owner_model_check() where rule_code='V14' and owner_principal='44300000-0000-4000-8000-000000000001'),'missing canonical handle detected');
select lives_ok('select atum_private.owner_model_check_record()','daily run persists diagnostics');
select ok(exists(select 1 from atum_private.owner_model_check_runs where violations>0),'injected violation reaches health result');
select is((atum.owner_model_health()->>'stale')::boolean,false,'health fresh after run');
select ok((atum.owner_model_health()->>'violations')::integer>0,'monitor sees injected violation count only');
-- Every client identity hits the same private operator boundary, including a CoS.
set local role authenticated;
select throws_ok('select * from atum_private.owner_model_agents','42501',null,'P7 owner cannot enumerate private operator projection');
select throws_ok('select * from atum_private.owner_model_registry','42501',null,'P7 admin cannot enumerate private registry');
select throws_ok('select * from atum_private.owner_model_check_results','42501',null,'P7 member cannot export private diagnostics');
select throws_ok('select * from atum.owner_model_check()','42501',null,'P7 CoS credential cannot use operator proof as a target route');
reset role;
insert into ledger.operations(id,kind,idempotency_key,fingerprint,principal,reference,result)
select gen_random_uuid(),'grant_promo','o0-injected-apple-company','synthetic-corruption',
 (row->>'company')::uuid,'apple-production:443099','{}'::jsonb from public.fp_legacy_before limit 1;
select case when to_regclass('atum_private.apple_transactions') is null then pass('Apple check dormant without purchase objects')
 else ok(exists(select 1 from atum.owner_model_check() where rule_code='V15'),'V15 refuses Apple operation credited to a company without transaction binding') end;
select * from finish();
rollback;
