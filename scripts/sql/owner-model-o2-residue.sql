begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
insert into atum.principals(id,kind) values('44900000-0000-4000-8000-000000000001','organization'),('44900000-0000-4000-8000-000000000002','agent');
-- Adversarial precondition: both routine seeds enabled, company has a zone.
insert into atum_private.owner_time_zones(owner,zone) values('44900000-0000-4000-8000-000000000001','Asia/Ho_Chi_Minh');
update atum_private.agent_routine_seed_settings set enabled=true where agent is null;
insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user,answering_mode)
 values('44900000-0000-4000-8000-000000000001','44900000-0000-4000-8000-000000000002','https://o2.test','O2','@o2:o2.test','local');
select is((select count(*) from atum.assistants where principal='44900000-0000-4000-8000-000000000002'),0::bigint,'company binding never creates a personal default assistant');
select is(atum_private.ensure_default_routines('44900000-0000-4000-8000-000000000002'),0,'direct company routine seed is a no-op');
select diag('surviving seed: '||seed_key) from atum_private.agent_routine_seeds where agent='44900000-0000-4000-8000-000000000002';
select diag(row_to_json(c)::text) from atum.owner_model_check() c where agent_principal='44900000-0000-4000-8000-000000000002';
select is((select count(*) from atum.owner_model_check() where rule_code in ('V7','V9') and agent_principal='44900000-0000-4000-8000-000000000002'),0::bigint,'no personal automation residue on company binding');
select * from finish();
rollback;
