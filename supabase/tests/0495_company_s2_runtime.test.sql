begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir fixtures/0467_company_host.seed.sql
update atum_private.agent_runtime set desired='stopped' where owner=current_setting('d0.company')::uuid;
select ok(atum_private.company_runtime_eligible(current_setting('d0.company')::uuid,current_setting('d0.agent')::uuid),'stopped company preserves scope');
select throws_ok($$select atum.cloud_controller_agent_sweep(current_setting('d0.controller')::uuid,repeat('c',64),e.executor,'{}'::jsonb) from atum_private.cloud_enrollments e where e.agent=current_setting('d0.agent')::uuid$$,'55000','runtime_fenced','stopped Hermes is excluded from controller sweep');
select ok(atum_private.company_runtime_eligible(current_setting('d0.company')::uuid,current_setting('d0.pair')::uuid),'stopped private pair preserves membership scope');
select is((select kind from atum.principals where id=current_setting('d0.company')::uuid),'organization','company stays organization');
select is(jsonb_array_length(atum.agent_runtime_host_enrollments()),2,'organization hosts discovered');
select throws_ok($$select atum.agent_runtime_host_account(r.computer,r.incarnation,encode(sha256(convert_to('d0-host-secret','UTF8')),'hex'),r.owner,r.agent,r.generation) from atum_private.agent_runtime r where r.agent=current_setting('d0.pair')::uuid$$,'P0001','matrix_denied','stopped company cannot acquire execution account facts');
select throws_ok($$select atum.company_host_binding('d0-company-runtime')$$,'P0001','matrix_denied','stopped intent cannot execute company operations');
select throws_ok($$select atum.agent_runtime_start(r.computer,r.incarnation,encode(sha256(convert_to('d0-host-secret','UTF8')),'hex'),r.agent,'owner',r.generation) from atum_private.agent_runtime r where r.agent=current_setting('d0.pair')::uuid$$,'55000','runtime_stale','stopped company cannot start');
select throws_ok($$select atum.company_host_execute('d0-company-runtime','{}')$$,'P0001','matrix_denied','stopped company cannot execute operations');
update atum_private.agent_runtime set desired='running' where owner=current_setting('d0.company')::uuid;
select lives_ok($$select atum.agent_runtime_host_account(r.computer,r.incarnation,encode(sha256(convert_to('d0-host-secret','UTF8')),'hex'),r.owner,r.agent,r.generation) from atum_private.agent_runtime r where r.agent=current_setting('d0.pair')::uuid$$,'running private pair account facts use native company profile');
select lives_ok($$select atum.agent_runtime_start(r.computer,r.incarnation,encode(sha256(convert_to('d0-host-secret','UTF8')),'hex'),r.agent,'owner',r.generation) from atum_private.agent_runtime r where r.agent=current_setting('d0.pair')::uuid$$,'G12 starts private company pair through live company scope');
select is(atum_private.company_runtime_scope(current_setting('d0.pair')::uuid)->>'payer',current_setting('d0.company'),'company remains payer');
update atum_private.agent_runtime set image='hermes:test',credential_binding='round3'
 where agent=current_setting('d0.agent')::uuid;
-- Real organization move lifecycle keeps discovery and drain authority.
-- 0466 requires platform rate-limit preparation before a Hermes cutover. Seed the verified
-- receipt for the company agent like 0464 does; receipt validation itself is covered by 0466.
update atum_private.agent_runtime r set ratelimit_override_receipt=jsonb_build_object(
 'matrix_user',a.matrix_user,'override',jsonb_build_object('messages_per_second',0,'burst_count',0),'cleanup','complete')
 from atum.matrix_agents a where a.principal=r.agent and a.owner=r.owner and r.agent=current_setting('d0.agent')::uuid;
select lives_ok($q$select atum.agent_runtime_begin(owner,agent,generation,'hermes',computer)
 from atum_private.agent_runtime where agent=current_setting('d0.agent')::uuid$q$,'organization begins move');
select ok(atum_private.company_runtime_eligible(current_setting('d0.company')::uuid,current_setting('d0.agent')::uuid),'moving organization keeps scope');
select is(jsonb_array_length(atum.agent_runtime_host_enrollments()),2,'moving organization remains discoverable');
select lives_ok($q$select atum.agent_runtime_guard(owner,agent,'hermes',generation,computer)
 from atum_private.agent_runtime where agent=current_setting('d0.agent')::uuid$q$,'moving organization retains draining guard');
select is((select jsonb_array_length(atum.agent_runtime_host_snapshot(computer,incarnation,
 encode(sha256(convert_to('d0-host-secret','UTF8')),'hex'))) from atum_private.agent_runtime
 where agent=current_setting('d0.agent')::uuid),1,'moving organization remains in host snapshot');
select lives_ok($q$select atum.agent_runtime_drained(owner,agent,generation,handover)
 from atum_private.agent_runtime where agent=current_setting('d0.agent')::uuid$q$,'organization drains');
select lives_ok($q$select atum.agent_runtime_finish(owner,agent,generation,handover,
 '{"version":1,"roomFrontiers":[],"acceptedUnanswered":[],"deliveryObligations":[],"schedules":[],"syncToken":null,"homeGeneration":1,"senderId":"round3","matrixDeviceId":null}',
 '{"drained":true,"stopped":true,"credentialsRevoked":true,"storageFenced":true}')
 from atum_private.agent_runtime where agent=current_setting('d0.agent')::uuid$q$,'organization finishes move');
update atum_private.company_memberships set admission_epoch=admission_epoch+1 where company=current_setting('d0.company')::uuid and member=current_setting('d0.member')::uuid;
select ok(not atum_private.company_runtime_eligible(current_setting('d0.company')::uuid,current_setting('d0.pair')::uuid),'changed membership epoch withdraws pair discovery');
select throws_ok($$select atum.cloud_controller_agent_sweep(current_setting('d0.controller')::uuid,repeat('c',64),e.executor,'{}'::jsonb) from atum_private.cloud_enrollments e where e.agent=current_setting('d0.agent')::uuid$$,'55000','runtime_fenced','controller sweep excludes Hermes independent of membership');
update atum_private.agent_runtime set runtime='controller' where agent=current_setting('d0.agent')::uuid;
select ok(not atum_private.company_runtime_eligible(current_setting('d0.company')::uuid,current_setting('d0.agent')::uuid),'legacy controller company excluded from S2 discovery');
select * from finish();
rollback;
