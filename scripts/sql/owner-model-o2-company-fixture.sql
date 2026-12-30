begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
select set_config('test.o2_person',(atum.matrix_resolve_principal('https://o2.test','parity-owner')->>'principal'),true);
select set_config('test.o2_agent',atum.matrix_assign_agent(current_setting('test.o2_person')::uuid,
 'https://o2.test','personal','@personal:o2.test')::text,true);
select atum.matrix_agent_create_begin(current_setting('test.o2_person')::uuid,'44900000-0000-4000-8000-000000000031','Parity helper');
select set_config('test.o2_agent',(atum.matrix_agent_create_finish(current_setting('test.o2_person')::uuid,
 '44900000-0000-4000-8000-000000000031','https://o2.test','parity-helper',
 '@'||(select username from atum_private.matrix_agent_create_requests where request='44900000-0000-4000-8000-000000000031')||':o2.test')->'agent'->>'principal'),true);
insert into atum.principals(id,kind) values('44900000-0000-4000-8000-000000000021','organization');
-- Both origins, every state, then subsequent updates exercise the actual triggers.
do $$ declare a uuid; s text; o text; begin
 for o in select unnest(array['created','hired']) loop
 for s in select unnest(array['provisioning','active','paused','retiring','retired']) loop
 a:=gen_random_uuid();insert into atum.principals(id,kind) values(a,'agent');
 insert into atum_private.company_agents(company,agent,origin,display_name,created_by,created_role)
 values('44900000-0000-4000-8000-000000000021',a,o,'Fixture',current_setting('test.o2_person')::uuid,'owner');
 insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user,answering_mode)
 values('44900000-0000-4000-8000-000000000021',a,'https://o2.test',a::text,'@'||a||':o2.test','local');
 insert into atum_private.company_agent_create_requests(company,request,actor,actor_role,username,display_name,agent,expires_at)
 values('44900000-0000-4000-8000-000000000021',a,current_setting('test.o2_person')::uuid,'owner',
 'agent-'||substr(replace(a::text,'-',''),1,20),'Fixture',a,clock_timestamp()+interval '1 hour');
 insert into atum_private.company_agent_identity_jobs(company,agent,request,username,state,issuer,mas_user,matrix_user)
 values('44900000-0000-4000-8000-000000000021',a,a,'agent-'||substr(replace(a::text,'-',''),1,20),
 case s when 'provisioning' then 'desired' when 'active' then 'bound' when 'paused' then 'attention' when 'retiring' then 'provisioned' else 'retired' end,
 'https://o2.test',a::text,'@'||a||':o2.test');
 update atum_private.company_agents set state=s,assignment_epoch=assignment_epoch+1 where agent=a;
 update atum.matrix_agents set answering_mode=answering_mode where principal=a;
 end loop;end loop;
end $$;
select is((select count(*) from atum_private.company_agents),10::bigint,'both origins in all five states');
select is((select count(*) from atum.assistants where owner_principal='44900000-0000-4000-8000-000000000021'),0::bigint,'no transient or retained company assistant');
select is((select count(*) from atum.owner_model_check() where owner_principal='44900000-0000-4000-8000-000000000021' and rule_code in ('V7','V9')),0::bigint,'P5: no personal seats or automation in any state');
select ok(not has_function_privilege('service_role','atum_private.company_agent_definition_write(uuid,uuid,bigint,bigint,text,text,jsonb)','execute'),'dark writer unavailable to service routes');
select ok(not has_table_privilege('service_role','atum_private.company_agents','insert'),'dark company records unavailable to service routes');
select set_config('test.o2_company_agent',(select agent::text from atum_private.company_agents where state='active' limit 1),true);
create function pg_temp.o2_write(company boolean,n text,av text,d jsonb) returns text language plpgsql as $$
declare a atum.assistants;c atum_private.company_agents;
begin
 if company then
 select * into c from atum_private.company_agents where agent=current_setting('test.o2_company_agent')::uuid;
 perform atum_private.company_agent_definition_write(c.company,c.agent,c.definition_revision,c.identity_revision,n,av,d);
 else
 select * into a from atum.assistants where principal=current_setting('test.o2_agent')::uuid;
 perform atum.matrix_write_agent_definition(a.owner_principal,a.id,a.definition_revision,a.identity_revision,n,av,d);
 end if;
 return 'accepted';
exception when others then return sqlstate;end $$;
create temp table o2_binding_cases(n text,av text,d jsonb);
insert into o2_binding_cases values('Helper','✦','{"schema_version":1,"soul":"hello","model_alias":"binh-minh","reasoning":null,"skills":[]}');
insert into o2_binding_cases select candidate.name,'✦',d from o2_binding_cases cross join unnest(array['', ' ', 'admin','Atum',repeat('a',41),E'bad\nname',null,'  Trimmed  ']) candidate(name);
insert into o2_binding_cases select 'Helper',candidate.symbol,d from o2_binding_cases cross join unnest(array['/file',':url',repeat('a',17),null,'🤖']) candidate(symbol) where n='Helper';
insert into o2_binding_cases values('Helper','✦',null),('Helper','✦','{}'),('Helper','✦','[]'),
 ('Helper','✦','{"schema_version":1,"soul":"hello","model_alias":"binh-minh","reasoning":null,"skills":[{"name":"test","sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]}');
select is(pg_temp.o2_write(true,'Helper','✦',d),'accepted','company writer accepts valid definition') from o2_binding_cases where n='Helper' and av='✦' and d->>'soul'='hello' and d->'skills'='[]'::jsonb;
select is(pg_temp.o2_write(false,'Helper','✦',d),'accepted','personal writer accepts the same valid definition') from o2_binding_cases where n='Helper' and av='✦' and d->>'soul'='hello' and d->'skills'='[]'::jsonb;
select is(pg_temp.o2_write(true,n,av,d),pg_temp.o2_write(false,n,av,d),'P6 binding acceptance: '||coalesce(n,'NULL')||' / '||coalesce(av,'NULL')) from o2_binding_cases;
select throws_ok($$update atum_private.company_agents set company=current_setting('test.o2_person')::uuid where agent=current_setting('test.o2_company_agent')::uuid$$,'22023','agent_owner_is_immutable','company ownership immutable');
select throws_ok($$update atum_private.company_agents set assignment_epoch=1 where agent=current_setting('test.o2_company_agent')::uuid$$,'23514','company_agent_epoch_regression','assignment epoch cannot fall');
select is((select count(distinct state) from atum_private.company_agent_identity_jobs),5::bigint,'identity jobs cover desired, provisioned, bound, attention and retired');
select throws_ok($$update atum_private.company_agent_create_requests set username='agent-00000000000000000000' where agent=current_setting('test.o2_company_agent')::uuid$$,'PT409','matrix_request_conflict','reserved request identity immutable');
select throws_ok($$update atum_private.company_agent_identity_jobs set request=gen_random_uuid() where agent=current_setting('test.o2_company_agent')::uuid$$,'23503',null,'identity job cannot leave its create request');
select * from finish();
rollback;
