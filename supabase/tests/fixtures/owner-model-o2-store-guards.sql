-- Included only on the O2 graph, after the real company native dispatch fixture.
-- Transactional schema expansion represents a future profile. The enclosing
-- savepoint restores the production constraint and every fixture change.
savepoint o2_store_future;
alter table atum_private.company_agent_native_tasks drop constraint company_agent_native_tasks_profile_check;
insert into atum.assistants(owner_principal,principal,identity_id,display_name,is_default)
select g.owner,g.agent,gen_random_uuid(),'Future company profile',false
from atum_private.cloud_model_grants g where token_digest=current_setting('t5.grant_digest')
and not exists(select 1 from atum.assistants s where s.principal=g.agent);
create function pg_temp.o2_store(profile text) returns jsonb language plpgsql as $$
begin
 update atum_private.company_agent_native_tasks set profile=o2_store.profile
 where task=(select company_task from atum_private.cloud_model_grants where token_digest=current_setting('t5.grant_digest'));
 return atum.matrix_store_cloud_model_binding(current_setting('t5.grant_digest'),current_setting('t5.controller')::uuid,repeat('7',64));
end $$;
select is(pg_temp.o2_store(profile)->>'kind','company_wallet','known Store company branch '||profile)
from unnest(array['atum.company-ai/1','atum.company-private-cos/1','atum.company-ai/2','atum.company-private-cos/2']) profile;
select throws_ok($$select pg_temp.o2_store('atum.company-created/3')$$,'42501','matrix_denied','future company profile cannot enter personal Store fallback');
select throws_ok($$select pg_temp.o2_store('atum.company-created/3')$$,'42501','matrix_denied','retry of future company profile remains denied');
rollback to o2_store_future;
