-- Uses the O0 populated history to assert zero errors across the whole graph.
-- Plain CI runs without that fixture and exercises its explicit pgTAP guard.
select to_regclass('public.o0_history_shape') is null as o0_harness_absent \gset
\if :o0_harness_absent
select plan(1);
select pass('0448 legacy check runs under the native O0 history harness');
select * from finish();
\quit
\endif
begin isolation level repeatable read;
select no_plan();
select is((select count(*) from atum.owner_model_check() where severity='error'),0::bigint,'baseline graph has zero errors');
-- Legacy pre-Matrix assistants can retain distinct auth owners and defaults.
insert into auth.users(id) values
 ('44800000-0000-4000-8000-000000000001'),
 ('44800000-0000-4000-8000-000000000002'),
 ('44800000-0000-4000-8000-000000000003');
insert into atum.assistants(owner_user_id,display_name,is_default,created_at) values
 ('44800000-0000-4000-8000-000000000001','Legacy one',true,'2026-09-05'),
 ('44800000-0000-4000-8000-000000000002','Legacy two',true,'2026-09-06'),
 ('44800000-0000-4000-8000-000000000003','Legacy three',true,'2026-09-07'),
 ('44800000-0000-4000-8000-000000000003','Legacy extra',false,'2026-09-08');
select is((select count(*) from atum_private.owner_model_check_pre_0448() where rule_code='V4' and owner_principal is null),1::bigint,'0443 reproduces the false NULL-owner V4');
select is((select count(*) from atum.owner_model_check() where severity='error'),0::bigint,'legacy actives produce zero errors');
select is((select count(*) from atum.owner_model_check() where rule_code='I_LEGACY_ASSISTANT' and severity='info' and owner_principal is null and agent_principal is null),4::bigint,'one information row per legacy assistant, matching retired reporting');
-- The recorder is the actual scheduled consumer of the successor function.
select lives_ok('select atum_private.owner_model_check_record()','scheduled recorder accepts legacy information');
select is((select violations from atum_private.owner_model_check_runs order by checked_at desc limit 1),0,'recorded health remains clean');
select is((select count(*) from atum_private.owner_model_check_results where rule_code='I_LEGACY_ASSISTANT'),4::bigint,'recorded diagnostics retain each legacy information row');
-- Retiring a legacy row removes it from this active-only information class.
update atum.assistants set status='retired' where display_name='Legacy extra' and owner_user_id='44800000-0000-4000-8000-000000000003';
select is((select count(*) from atum.owner_model_check() where rule_code='I_LEGACY_ASSISTANT'),3::bigint,'retired NULL-owner assistant excluded from active legacy information');
-- Corrupt only the disposable fixture, bypassing the existing unique index
-- inside a savepoint so the check can prove detection of two real defaults.
savepoint two_defaults;
drop index atum.assistants_principal_default_key;
update atum.assistants set is_default=true where id=(
 select id from atum.assistants where owner_principal=(select id from public.o0_people where name='owner')
 and status='active' and not is_default order by id limit 1);
select is((select count(*) from atum.owner_model_check() where rule_code='V4' and severity='error' and owner_principal=(select id from public.o0_people where name='owner')),1::bigint,'real owner with two defaults still raises V4');
rollback to two_defaults;
select ok(not has_function_privilege('authenticated','atum.owner_model_check()','execute'),'successor remains private');
select ok(has_function_privilege('service_role','atum.owner_model_check()','execute'),'service can execute successor');
select ok(not has_function_privilege('service_role','atum_private.owner_model_check_pre_0448()','execute'),'retained predecessor has no service entry point');
select * from finish();
rollback;
