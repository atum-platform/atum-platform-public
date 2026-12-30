-- 0233 phone assistant lifecycle over the existing cloud controller.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

-- Minimal cloud owner/controller fixture. Keep this lifecycle proof independent
-- of invocation/model-grant/Drive fixtures that it never exercises.
insert into atum.cloud_trial_offers(
  version,disclosure_version,enabled,model_alias,model_micro_protons,compute_seconds,concurrent_tasks)
values(161,1,true,'default',3000,120,1);
insert into atum_private.cloud_disclosures(kind,version,active) values('cloud',1,true);
insert into atum_private.cloud_controllers(id,active,capacity)
values('16100000-0000-4000-8000-000000000001',true,2);
insert into atum_private.cloud_controller_credentials(controller,digest)
values('16100000-0000-4000-8000-000000000001',repeat('c',64));
insert into atum_private.cloud_runtime_revisions(revision,capabilities,definition_revision,active)
values('64d4840438','["browser","files","models","shell"]',7,true);
insert into atum_private.cloud_dispatch_policy(model_ceiling_micro_protons,compute_seconds,aliases)
values(600,60,'["default"]');
select set_config('f.owner',atum.matrix_resolve_principal(
  'https://authority.test/','01JDRVCMPNXQ7R8S9T0V2W3X4Y')->>'principal',true);
select set_config('f.agent',atum.matrix_assign_agent(current_setting('f.owner')::uuid,
  'https://authority.test/','file-agent','@file-agent:authority.test')::text,true);
select atum.cloud_trial_decide(
  current_setting('f.owner')::uuid,gen_random_uuid(),'accept',161,1);
create temporary table existing_enrollment as select atum.cloud_enrollment_create(
  current_setting('f.owner')::uuid,jsonb_build_object(
    'requestId',gen_random_uuid(),'kind','cloud','agentPrincipal',current_setting('f.agent'),
    'ownerDevice','OWNER','disclosureVersion',1)) r;

select set_config('l.request','23200000-0000-4000-8000-000000000002',true);

select has_table('atum_private','mobile_agent_lifecycle_requests',
  'phone lifecycle state is durable private platform state');
select has_function('atum','mobile_agent_lifecycle_capability',array['uuid'],
  'the owner capability read exists');
select has_function('atum','mobile_agent_lifecycle_begin',array['uuid','jsonb'],
  'the owner begin receipt exists');
select has_function('atum','mobile_agent_lifecycle_resume',array['uuid','uuid'],
  'the opaque UUID resume exists');
select has_function('atum','cloud_controller_agent_lifecycle_room',array['uuid','uuid','text','text'],
  'the authenticated controller room binding exists');
select ok(has_function_privilege('service_role','atum.mobile_agent_lifecycle_begin(uuid,jsonb)','EXECUTE')
    and has_function_privilege('service_role','atum.cloud_controller_agent_lifecycle_room(uuid,uuid,text,text)','EXECUTE')
    and not has_function_privilege('authenticated','atum.mobile_agent_lifecycle_begin(uuid,jsonb)','EXECUTE')
    and not has_table_privilege('service_role','atum_private.mobile_agent_lifecycle_requests','SELECT'),
  'clients and service composition cannot bypass the lifecycle functions');

select ok((atum.mobile_agent_lifecycle_capability(current_setting('f.owner')::uuid)->>'available')::boolean,
  'a funded owner with one remaining controller slot sees New Assistant available');

create temporary table agent_begin as select atum.matrix_agent_create_begin(
  current_setting('f.owner')::uuid,current_setting('l.request')::uuid,'Alfred') r;
create temporary table lifecycle_begin as select atum.mobile_agent_lifecycle_begin(
  current_setting('f.owner')::uuid,jsonb_build_object(
    'requestId',current_setting('l.request'),'displayName','Alfred',
    'ownerDevice','ATUM_IOS_DEVICE','disclosureVersion',1)) r;
select is((select r->>'displayName' from lifecycle_begin),'Alfred',
  'begin stores the normalized intent before any external identity effect');
select is(atum.mobile_agent_lifecycle_begin(current_setting('f.owner')::uuid,
  jsonb_build_object('requestId',current_setting('l.request'),'displayName','Alfred',
    'ownerDevice','ATUM_IOS_DEVICE','disclosureVersion',1)),(select r from lifecycle_begin),
  'an exact begin retry replays the durable intent');
select throws_ok(format($q$select atum.mobile_agent_lifecycle_begin(%L::uuid,
  jsonb_build_object('requestId',%L,'displayName','Another','ownerDevice','ATUM_IOS_DEVICE','disclosureVersion',1))$q$,
  current_setting('f.owner'),current_setting('l.request')),
  'PT409','matrix_conflict','the request UUID cannot be rebound to different begin bytes');

create temporary table agent_finish as select atum.matrix_agent_create_finish(
  current_setting('f.owner')::uuid,current_setting('l.request')::uuid,
  'https://authority.test/','LIFECYCLE_AGENT',
  '@'||(select r->>'username' from agent_begin)||':authority.test') r;
select set_config('l.agent',(select r->'agent'->>'principal' from agent_finish),true);
select set_config('l.assistant',(select r->'agent'->>'id' from agent_finish),true);
select atum.mobile_agent_lifecycle_bind_agent(current_setting('f.owner')::uuid,
  current_setting('l.request')::uuid,current_setting('l.agent')::uuid);

-- The composed Shell writes this deterministic default before enrollment.
select atum.matrix_write_agent_definition(current_setting('f.owner')::uuid,
  current_setting('l.assistant')::uuid,0,
  (atum.matrix_read_agent_definition(current_setting('f.owner')::uuid,
    current_setting('l.assistant')::uuid)->>'identity_revision')::bigint,
  'Alfred','',jsonb_build_object('schema_version',1,'soul','',
    'model_alias','binh-minh','reasoning',null,'skills','[]'::jsonb));

create temporary table lifecycle_enrollment as select atum.cloud_enrollment_create(
  current_setting('f.owner')::uuid,jsonb_build_object(
    'requestId',current_setting('l.request'),'kind','cloud',
    'agentPrincipal',current_setting('l.agent'),'ownerDevice','ATUM_IOS_DEVICE',
    'disclosureVersion',1)) r;
select set_config('l.enrollment',(select r->'enrollment'->>'enrollmentId' from lifecycle_enrollment),true);
select set_config('l.executor',(select r->'enrollment'->>'executorId' from lifecycle_enrollment),true);
select atum.mobile_agent_lifecycle_bind_enrollment(current_setting('f.owner')::uuid,
  current_setting('l.request')::uuid,current_setting('l.enrollment')::uuid);

select ok((select value->>'state'='creating_room'
    and value->'assistant'->>'principal'=current_setting('l.agent')
    and (value->'assistant'->>'definition_revision')::bigint=1
    and value->'enrollment'->>'enrollmentId'=current_setting('l.enrollment')
    and not value ? 'roomId'
  from (select atum.mobile_agent_lifecycle_snapshot(current_setting('f.owner')::uuid,
    current_setting('l.request')::uuid) value) snapshot),
  'the owner sees only authoritative identity, definition and enrollment state before a room exists');

select ok((select item->'conversationBootstrap'='true'::jsonb
  from jsonb_array_elements(atum.cloud_controller_assignments(
    '16100000-0000-4000-8000-000000000001',repeat('c',64),null)->'assignments') item
  where item->>'executorId'=current_setting('l.executor')),
  'only the authenticated assignment asks the controller to bootstrap a room');

select is(atum.cloud_controller_agent_lifecycle_room(
  '16100000-0000-4000-8000-000000000001',current_setting('l.executor')::uuid,
  repeat('c',64),'!alfred:authority.test')->>'roomId','!alfred:authority.test',
  'the controller binds its exact canonical room');
select is(atum.cloud_controller_agent_lifecycle_room(
  '16100000-0000-4000-8000-000000000001',current_setting('l.executor')::uuid,
  repeat('c',64),'!alfred:authority.test')->>'roomId','!alfred:authority.test',
  'an exact lost room-binding response replays');
select throws_ok(format($q$select atum.cloud_controller_agent_lifecycle_room(
  '16100000-0000-4000-8000-000000000001',%L::uuid,%L,'!twin:authority.test')$q$,
  current_setting('l.executor'),repeat('c',64)),
  'PT409','matrix_conflict','a second room can never replace the canonical room');
select ok(not exists(select 1 from jsonb_array_elements(atum.cloud_controller_assignments(
    '16100000-0000-4000-8000-000000000001',repeat('c',64),null)->'assignments') item
  where item->>'executorId'=current_setting('l.executor') and item ? 'conversationBootstrap'),
  'binding the room advances the assignment and clears bootstrap intent');

create temporary table lifecycle_session as select atum.cloud_controller_session_begin(
  '16100000-0000-4000-8000-000000000001',current_setting('l.executor')::uuid,
  repeat('c',64),'create') r;
select atum.cloud_controller_session_finish(
  '16100000-0000-4000-8000-000000000001',current_setting('l.executor')::uuid,
  repeat('c',64),(select (r->>'operationId')::uuid from lifecycle_session),
  'LifecycleSession',clock_timestamp()+interval '30 minutes');
select atum.cloud_enrollment_trust('16100000-0000-4000-8000-000000000001',
  current_setting('l.executor')::uuid,
  '{"report":"trusted","crossSigned":false,"backupReadable":false}');
select atum.matrix_agent_set_answering_mode(current_setting('f.owner')::uuid,
  current_setting('l.agent')::uuid,'cloud','local');
select atum.cloud_controller_operation('16100000-0000-4000-8000-000000000001',repeat('c',64),
  'lease',current_setting('l.executor')::uuid,jsonb_build_object(
    'operation','acquire','executorId',current_setting('l.executor'),'protocol',3,
    'readiness',jsonb_build_object('runtimeRevision','64d4840438',
      'capabilities','["browser","files","models","shell"]'::jsonb,
      'definitionRevision',7,'agentConversation',true)));

select ok((select value->>'state'='ready'
    and value->>'roomId'='!alfred:authority.test'
    and value->'assistant'->>'answering'='cloud'
    and value->'enrollment'->'conversationReady'='true'::jsonb
  from (select atum.mobile_agent_lifecycle_snapshot(current_setting('f.owner')::uuid,
    current_setting('l.request')::uuid) value) snapshot),
  'ready requires the bound room plus the live trusted conversation-capable lease');
select is(atum.mobile_agent_lifecycle_resume(current_setting('f.owner')::uuid,
  current_setting('l.request')::uuid)->>'requestId',current_setting('l.request'),
  'resume needs only the opaque UUID and returns the same lifecycle');
select is((select count(*) from atum_private.mobile_agent_lifecycle_requests
  where owner=current_setting('f.owner')::uuid and request=current_setting('l.request')::uuid),1::bigint,
  'all retries retain one lifecycle row');

select * from finish();
rollback;
