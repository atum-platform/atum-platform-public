-- Synthetic funded, trusted and dispatched task. Shared by SQL and real network seam tests.
insert into atum.cloud_trial_offers(version,disclosure_version,enabled,model_alias,model_micro_protons,compute_seconds,concurrent_tasks)
  values(161,1,true,'default',3000,120,1);
insert into atum_private.cloud_disclosures(kind,version,active) values('cloud',1,true);
insert into atum_private.cloud_controllers(id,active,capacity) values('16100000-0000-4000-8000-000000000001',true,2);
insert into atum_private.cloud_controller_credentials(controller,digest) values('16100000-0000-4000-8000-000000000001',repeat('c',64));
insert into atum_private.cloud_runtime_revisions(revision,capabilities,definition_revision,active) values('64d4840438','["browser","files","models","shell"]',7,true);
insert into atum_private.cloud_dispatch_policy(model_ceiling_micro_protons,compute_seconds,aliases) values(600,60,'["default"]');
select set_config('f.owner',atum.matrix_resolve_principal('https://authority.test/','01JDRVCMPNXQ7R8S9T0V2W3X4Y')->>'principal',true);
select set_config('f.agent',atum.matrix_assign_agent(current_setting('f.owner')::uuid,'https://authority.test/','file-agent','@file-agent:authority.test')::text,true);
select ledger.grant_promo(current_setting('f.owner')::uuid,1000000000000,
  'test-wallet','test-wallet:cloud-file-fixture');
select atum.cloud_trial_decide(current_setting('f.owner')::uuid,gen_random_uuid(),'accept',161,1);
create temporary table fe as select atum.cloud_enrollment_create(current_setting('f.owner')::uuid,jsonb_build_object(
  'requestId',gen_random_uuid(),'kind','cloud','agentPrincipal',current_setting('f.agent'),'ownerDevice','OWNER','disclosureVersion',1)) r;
select set_config('f.executor',(select r->'enrollment'->>'executorId' from fe),true);
create temporary table fs as select atum.cloud_controller_session_begin('16100000-0000-4000-8000-000000000001',current_setting('f.executor')::uuid,repeat('c',64),'create') r;
select atum.cloud_controller_session_finish('16100000-0000-4000-8000-000000000001',current_setting('f.executor')::uuid,repeat('c',64),
  (select (r->>'operationId')::uuid from fs),'FileSession',clock_timestamp()+interval '30 minutes');
select atum.cloud_enrollment_handoff(current_setting('f.owner')::uuid,(select (r->'enrollment'->>'enrollmentId')::uuid from fe),'OWNER');
select atum.cloud_enrollment_trust('16100000-0000-4000-8000-000000000001',current_setting('f.executor')::uuid,'{"report":"trusted","crossSigned":true,"backupReadable":true}');
-- A cloud executor holds a lease only for an agent that answers in the cloud (0214).
select atum.matrix_agent_set_answering_mode(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'cloud','local');
create temporary table fl as select atum.cloud_controller_operation('16100000-0000-4000-8000-000000000001',repeat('c',64),'lease',current_setting('f.executor')::uuid,
  jsonb_build_object('operation','acquire','executorId',current_setting('f.executor'),'protocol',3,
    'readiness',jsonb_build_object('runtimeRevision','64d4840438','capabilities','["browser","files","models","shell"]'::jsonb,'definitionRevision',7))) r;
create temporary table fc as select atum.cloud_controller_operation('16100000-0000-4000-8000-000000000001',repeat('c',64),'invocations',current_setting('f.executor')::uuid,
  jsonb_build_object('operation','claim','executorId',current_setting('f.executor'),'roomId','!files:test','eventId','$files','requestHash',repeat('a',64),
    'senderDevice','OWNER','protocol',3,'admission','automatic','leaseToken',(select r->>'leaseToken' from fl))) r;
select set_config('f.invocation',(select r->>'invocationId' from fc),true);
create temporary table fd as select atum.cloud_controller_operation('16100000-0000-4000-8000-000000000001',repeat('c',64),'invocations',current_setting('f.executor')::uuid,
  jsonb_build_object('operation','dispatch','executorId',current_setting('f.executor'),'roomId','!files:test','eventId','$files','requestHash',repeat('a',64),
    'senderDevice','OWNER','protocol',3,'admission','automatic','leaseToken',(select r->>'leaseToken' from fl),'invocationId',current_setting('f.invocation')));
select atum.drive_mapping_provision_begin('https://authority.test/','01JDRVCMPNXQ7R8S9T0V2W3X4Y');
select atum.drive_mapping_provision_finish(current_setting('f.owner')::uuid,
  coalesce(nullif(current_setting('f.cs3_owner',true),''),'DriveUser-161'),
  coalesce(nullif(current_setting('f.personal_space',true),''),'storage$personal'));

-- 0361 makes saved policies the product default. This long-lived shared fixture
-- predates policy selection and is included by migration-level suites that need
-- to reach their own authority after the initial real cloud turn. Leave those
-- suites on the explicit unsaved compatibility path; policy/default behavior is
-- covered by 0224, 0159 and 0361 directly.
do $$ begin
  if to_regclass('atum_private.matrix_execution_policies') is not null then
    execute 'delete from atum_private.matrix_execution_policies where owner=$1 and agent=$2'
      using current_setting('f.owner')::uuid,current_setting('f.agent')::uuid;
  end if;
end $$;
