begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir fixtures/0467_company_host.seed.sql
-- The fixture's pre-existing S2 shared row is replaced with an unplaced controller.
delete from atum_private.agent_runtime_credentials where agent=current_setting('d0.agent')::uuid;
delete from atum_private.agent_runtime where agent=current_setting('d0.agent')::uuid;
create temp table six_owners as select gen_random_uuid() owner,gen_random_uuid() agent from generate_series(1,6);
insert into atum.principals(id,kind) select owner,'human' from six_owners union all select agent,'agent' from six_owners;
insert into atum_private.agent_runtime(owner,agent,generation) select owner,agent,7 from six_owners;
create temp table owner_before as select r.* from atum_private.agent_runtime r join six_owners s using(agent);
select lives_ok($$select atum.company_runtime_fresh_check(current_setting('d0.company')::uuid,current_setting('d0.agent')::uuid)$$,'read-only preflight before configure');
select lives_ok($$select atum.agent_runtime_configure(current_setting('d0.company')::uuid,current_setting('d0.agent')::uuid,
 (select computer from atum_private.agent_runtime where agent=current_setting('d0.pair')::uuid),
 (select incarnation from atum_private.agent_runtime where agent=current_setting('d0.pair')::uuid),
 'hermes:test','/fresh/company','company-test')$$,'configure uses native company lifecycle');
update atum_private.agent_runtime r set ratelimit_override_receipt=jsonb_build_object('matrix_user',a.matrix_user,
 'override',jsonb_build_object('messages_per_second',0,'burst_count',0),'cleanup','complete')
 from atum.matrix_agents a where r.agent=a.principal and r.agent=current_setting('d0.agent')::uuid;
insert into atum_private.cloud_agent_home(agent_principal,owner_principal,generation,manifest_key,manifest_sha256,size_bytes,image_digest,config_digest,quiesced,parent_generation,committed_lease_generation)
 values(current_setting('d0.agent')::uuid,current_setting('d0.company')::uuid,1,'history',repeat('a',64),0,'sha256:'||repeat('b',64),'sha256:'||repeat('c',64),true,0,1);
select throws_ok($$select atum.company_runtime_fresh_begin(current_setting('d0.company')::uuid,current_setting('d0.agent')::uuid,0)$$,
 'P0001','company_fresh_history_requires_export','committed legacy memory refuses fresh');
select throws_ok($$select atum.company_runtime_fresh_check(current_setting('d0.company')::uuid,current_setting('d0.agent')::uuid)$$,
 'P0001','company_fresh_history_requires_export','preflight shares history refusal');
delete from atum_private.cloud_agent_home where agent_principal=current_setting('d0.agent')::uuid;
insert into atum_private.company_ai_leases(executor,assignment_epoch,home_epoch,holder,token,generation,acquired_at,expires_at)
 select executor,1,1,gen_random_uuid(),repeat('t',32),1,clock_timestamp(),clock_timestamp()+interval '90 seconds'
 from atum_private.company_ai_agents where agent=current_setting('d0.agent')::uuid;
select throws_ok($$select atum.company_runtime_fresh_begin(current_setting('d0.company')::uuid,current_setting('d0.agent')::uuid,0)$$,
 'P0001','company_fresh_busy','live native company lease refuses placement');
update atum_private.company_ai_leases set acquired_at=clock_timestamp()-interval '2 minutes',expires_at=clock_timestamp()-interval '1 minute'
 where executor=(select executor from atum_private.company_ai_agents where agent=current_setting('d0.agent')::uuid);
select lives_ok($$select atum.company_runtime_fresh_begin(current_setting('d0.company')::uuid,current_setting('d0.agent')::uuid,0)$$,'empty company begins native move');
select throws_ok($$select atum.company_ai_controller(current_setting('d0.controller')::uuid,repeat('c',64),
 (select executor from atum_private.company_ai_agents where agent=current_setting('d0.agent')::uuid),'lease','{}')$$,
 '55000','runtime_fenced','legacy company lease/custody fenced during move');
select throws_ok($$select atum.company_runtime_fresh_finish(owner,agent,generation,handover,'{}') from atum_private.agent_runtime where agent=current_setting('d0.agent')::uuid$$,
 'P0001','company_fresh_evidence_required','cannot invent external fencing');
select throws_ok($$select atum.company_runtime_fresh_finish(owner,agent,generation,handover,
 '{"drained":true,"stopped":true,"credentialsRevoked":true,"storageFenced":true,"freshHomeVerified":true,"legacyHomeEmptyVerified":true,"evidenceId":"test"}')
 from atum_private.agent_runtime where agent=current_setting('d0.agent')::uuid$$,
 'P0001','company_fresh_evidence_required','old MAS revoke readback is mandatory');
select lives_ok($$select atum.company_runtime_fresh_finish(owner,agent,generation,handover,
 '{"drained":true,"stopped":true,"credentialsRevoked":true,"storageFenced":true,"freshHomeVerified":true,"legacyHomeEmptyVerified":true,"oldMasSessionRevokeReadbackVerified":true,"evidenceId":"synthetic-test-only"}')
 from atum_private.agent_runtime where agent=current_setting('d0.agent')::uuid$$,'finish accepts trusted operator fence');
select is((select count(*)::integer from atum_private.agent_runtime where agent=current_setting('d0.agent')::uuid and runtime='hermes'),1,'exactly one S2 binding');
select is((select manifest->>'receipt' from atum_private.agent_runtime where agent=current_setting('d0.agent')::uuid),'fresh, nothing exported','honest receipt');
select is((select manifest->>'homeGeneration' from atum_private.agent_runtime where agent=current_setting('d0.agent')::uuid),'0','no synthesized exported generation');
select throws_ok($$select atum.company_runtime_fresh_begin(current_setting('d0.company')::uuid,current_setting('d0.agent')::uuid,1)$$,
 'P0001','company_fresh_already_placed','second placement refused');
select throws_ok($$select atum.company_ai_controller(current_setting('d0.controller')::uuid,repeat('c',64),
 (select executor from atum_private.company_ai_agents where agent=current_setting('d0.agent')::uuid),'lease','{}')$$,
 '55000','runtime_fenced','legacy company remains fenced after finish');
select throws_ok($$select atum.company_ai_intake(current_setting('d0.controller')::uuid,repeat('c',64),
 jsonb_build_object('executorId',(select executor from atum_private.company_ai_agents where agent=current_setting('d0.agent')::uuid)), '{}')$$,
 '55000','runtime_fenced','intake fenced after finish');
select throws_ok($$select atum.company_ai_invocation(current_setting('d0.controller')::uuid,repeat('c',64),
 (select executor from atum_private.company_ai_agents where agent=current_setting('d0.agent')::uuid),'{}')$$,
 '55000','runtime_fenced','invocation fenced after finish');
select lives_ok($$select atum.agent_runtime_begin(owner,agent,generation,'controller',computer) from atum_private.agent_runtime where agent=current_setting('d0.agent')::uuid$$,'rollback begins native move');
select lives_ok($$select atum.agent_runtime_drained(owner,agent,generation,handover) from atum_private.agent_runtime where agent=current_setting('d0.agent')::uuid$$,'rollback drains');
select lives_ok($$select atum.agent_runtime_finish(owner,agent,generation,handover,manifest,
 '{"drained":true,"stopped":true,"credentialsRevoked":true,"storageFenced":true}') from atum_private.agent_runtime where agent=current_setting('d0.agent')::uuid$$,'rollback finishes native move');
select is((select runtime from atum_private.agent_runtime where agent=current_setting('d0.agent')::uuid),'controller','rollback restores controller authority');
select ok(not exists(select 1 from owner_before b full join (select r.* from atum_private.agent_runtime r join six_owners s using(agent)) a using(agent) where to_jsonb(a) is distinct from to_jsonb(b)),'all six personal owner rows unchanged');
select * from finish();
rollback;
