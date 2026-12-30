-- 0312: GET /agents `roomId` is the room the platform bound for the agent (fixture: 0233's phone assistant lifecycle).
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

-- The roster row of the lifecycle agent, as GET /agents reads it.
create or replace function pg_temp.roster_room(p_owner uuid,p_agent uuid) returns jsonb
language sql as $$
  select item->'roomId' from jsonb_array_elements(atum.matrix_agents_projection(p_owner)) item
  where item->>'principal'=p_agent::text;
$$;

select has_function('atum_private','canonical_agent_rooms_from_lifecycle',array[]::text[],
  'the backfill is a function, so it can be run again');
select ok(has_function_privilege('service_role','atum_private.canonical_agent_rooms_from_lifecycle()','EXECUTE')
    and not has_function_privilege('authenticated','atum_private.canonical_agent_rooms_from_lifecycle()','EXECUTE')
    and not has_function_privilege('anon','atum_private.canonical_agent_rooms_from_lifecycle()','EXECUTE')
    and not has_function_privilege('public','atum_private.canonical_agent_rooms_from_lifecycle()','EXECUTE'),
  'recording rooms stays a service-only mechanism');

select is(pg_temp.roster_room(current_setting('f.owner')::uuid,current_setting('l.agent')::uuid),'null'::jsonb,
  'before the controller binds a room the roster says explicit null');

-- Binding the room records it as the agent's canonical room.
select is(atum.cloud_controller_agent_lifecycle_room(
  '16100000-0000-4000-8000-000000000001',current_setting('l.executor')::uuid,
  repeat('c',64),'!alfred:authority.test')->>'roomId','!alfred:authority.test',
  'the controller binds its exact canonical room');
select is(pg_temp.roster_room(current_setting('f.owner')::uuid,current_setting('l.agent')::uuid),
  to_jsonb('!alfred:authority.test'::text),'GET /agents carries the bound room as roomId');
select is((select count(*) from atum_private.canonical_rooms
  where owner=current_setting('f.owner')::uuid and agent=current_setting('l.agent')::uuid),1::bigint,
  'one recorded mapping for the agent');

-- A lost-response replay changes nothing; a second room still cannot replace the bound one.
select is(atum.cloud_controller_agent_lifecycle_room(
  '16100000-0000-4000-8000-000000000001',current_setting('l.executor')::uuid,
  repeat('c',64),'!alfred:authority.test')->>'roomId','!alfred:authority.test','an exact replay still answers');
select throws_ok(format($q$select atum.cloud_controller_agent_lifecycle_room(
  '16100000-0000-4000-8000-000000000001',%L::uuid,%L,'!twin:authority.test')$q$,
  current_setting('l.executor'),repeat('c',64)),
  'PT409','matrix_conflict','a second room never replaces the bound room');
select is(pg_temp.roster_room(current_setting('f.owner')::uuid,current_setting('l.agent')::uuid),
  to_jsonb('!alfred:authority.test'::text),'the roster still names the first room');

-- A replay heals a bound room that was never recorded (a row bound before this migration), and the backfill does the same.
delete from atum_private.canonical_rooms where owner=current_setting('f.owner')::uuid and agent=current_setting('l.agent')::uuid;
select is(pg_temp.roster_room(current_setting('f.owner')::uuid,current_setting('l.agent')::uuid),'null'::jsonb,
  'an unrecorded row reads null, never a guess');
select is(atum_private.canonical_agent_rooms_from_lifecycle(),1,
  'the backfill records the one bound, unrecorded room');
select is(pg_temp.roster_room(current_setting('f.owner')::uuid,current_setting('l.agent')::uuid),
  to_jsonb('!alfred:authority.test'::text),'and the roster names it');
select is(atum_private.canonical_agent_rooms_from_lifecycle(),0,'the backfill is idempotent');

-- An existing mapping is never replaced by the lifecycle record or the backfill (moves stay deferred).
update atum_private.canonical_rooms set room_id='!moved:authority.test'
  where owner=current_setting('f.owner')::uuid and agent=current_setting('l.agent')::uuid;
select is(atum_private.canonical_agent_rooms_from_lifecycle(),0,'the backfill leaves a recorded mapping alone');
select is(atum.cloud_controller_agent_lifecycle_room(
  '16100000-0000-4000-8000-000000000001',current_setting('l.executor')::uuid,
  repeat('c',64),'!alfred:authority.test')->>'roomId','!alfred:authority.test','an exact replay still answers after a move');
select is(pg_temp.roster_room(current_setting('f.owner')::uuid,current_setting('l.agent')::uuid),
  to_jsonb('!moved:authority.test'::text),'the recorded mapping stays');

select * from finish();
rollback;
