begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql

create function pg_temp.cloud_enrollment() returns jsonb language sql as $$
  select item from jsonb_array_elements(atum.cloud_enrollments_list(current_setting('f.owner')::uuid)->'enrollments') item
  where item->>'executorId'=current_setting('f.executor');
$$;

select is(pg_temp.cloud_enrollment()->'conversationReady','false'::jsonb,
  'an active trusted enrollment remains not ready when its live lease omitted the capability');
select ok(not (pg_temp.cloud_enrollment() ? 'readiness'),
  'the owner projection never exposes the private controller readiness object');

select throws_ok($$select atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',jsonb_build_object(
  'operation','acquire','executorId',current_setting('f.executor'),'protocol',3,'leaseToken',(select r->>'leaseToken' from fl),
  'readiness',jsonb_build_object('runtimeRevision','64d4840438','capabilities','["browser","files","models","shell"]'::jsonb,
    'definitionRevision',7,'agentConversation',false)))$$,'P0001','matrix_invalid',
  'a false capability is rejected instead of being confused with an affirmative advertisement');
select throws_ok($$select atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',jsonb_build_object(
  'operation','acquire','executorId',current_setting('f.executor'),'protocol',3,'leaseToken',(select r->>'leaseToken' from fl),
  'readiness',jsonb_build_object('runtimeRevision','64d4840438','capabilities','["browser","files","models","shell"]'::jsonb,
    'definitionRevision',7,'agentConversation','true')))$$,'P0001','matrix_invalid',
  'a string capability is rejected');
select throws_ok($$select atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',jsonb_build_object(
  'operation','acquire','executorId',current_setting('f.executor'),'protocol',3,'leaseToken',(select r->>'leaseToken' from fl),
  'readiness',jsonb_build_object('runtimeRevision','64d4840438','capabilities','["browser","files","models","shell"]'::jsonb,
    'definitionRevision',7,'agentConversation',null)))$$,'P0001','matrix_invalid',
  'a null capability is rejected');
select is(pg_temp.cloud_enrollment()->'conversationReady','false'::jsonb,
  'invalid advertisements cannot mutate readiness');

create temporary table ready_lease as select atum.cloud_controller_lease(
  '16100000-0000-4000-8000-000000000001',jsonb_build_object(
    'operation','acquire','executorId',current_setting('f.executor'),'protocol',3,'leaseToken',(select r->>'leaseToken' from fl),
    'readiness',jsonb_build_object('runtimeRevision','64d4840438','capabilities','["browser","files","models","shell"]'::jsonb,
      'definitionRevision',7,'agentConversation',true))) r;
select is((select r->>'held' from ready_lease),'true','the authenticated controller can renew its exact lease with readiness');
select is((select r->>'leaseToken' from ready_lease),(select r->>'leaseToken' from fl),
  'readiness renewal does not rotate a healthy lease term');
select is(pg_temp.cloud_enrollment()->'conversationReady','true'::jsonb,
  'the owner projection is true only for the matching current live lease and affirmative readiness');

update atum_private.matrix_lease_attempts t set attempted_at=l.acquired_at-interval '1 second'
  from atum_private.matrix_executor_leases l where t.executor=current_setting('f.executor')::uuid
    and l.agent=t.agent;
select is(pg_temp.cloud_enrollment()->'conversationReady','false'::jsonb,
  'readiness from before the current lease term cannot authorize that term');
update atum_private.matrix_lease_attempts set attempted_at=clock_timestamp()
  where executor=current_setting('f.executor')::uuid;
select is(pg_temp.cloud_enrollment()->'conversationReady','true'::jsonb,
  'current-term readiness is restored for the remaining lease checks');

-- A separately enrolled agent can publish an affirmative readiness record, but
-- that record must never satisfy this enrollment's executor/agent binding.
select set_config('f.second_request','20900000-0000-4000-8000-000000000001',true);
create temporary table second_agent_request as select atum.matrix_agent_create_begin(
  current_setting('f.owner')::uuid,current_setting('f.second_request')::uuid,'Readiness Peer') r;
create temporary table second_agent as select atum.matrix_agent_create_finish(
  current_setting('f.owner')::uuid,current_setting('f.second_request')::uuid,
  'https://authority.test/','readiness-peer','@'||(r->>'username')||':authority.test') r
  from second_agent_request;
select set_config('f.second_agent',(select r->'agent'->>'principal' from second_agent),true);
create temporary table second_enrollment as select atum.cloud_enrollment_create(
  current_setting('f.owner')::uuid,jsonb_build_object('requestId','20900000-0000-4000-8000-000000000002',
    'kind','cloud','agentPrincipal',current_setting('f.second_agent'),'ownerDevice','OWNER','disclosureVersion',1)) r;
select set_config('f.second_executor',(select r->'enrollment'->>'executorId' from second_enrollment),true);
create temporary table second_session as select atum.cloud_controller_session_begin(
  '16100000-0000-4000-8000-000000000001',current_setting('f.second_executor')::uuid,repeat('c',64),'create') r;
select ok(atum.cloud_controller_session_finish('16100000-0000-4000-8000-000000000001',
  current_setting('f.second_executor')::uuid,repeat('c',64),(select (r->>'operationId')::uuid from second_session),
  'ReadinessPeerSession',clock_timestamp()+interval '30 minutes'),'the second cloud agent becomes active through its own controller session');
select atum.cloud_enrollment_handoff(current_setting('f.owner')::uuid,
  (select (r->'enrollment'->>'enrollmentId')::uuid from second_enrollment),'OWNER');
select atum.cloud_enrollment_trust('16100000-0000-4000-8000-000000000001',
  current_setting('f.second_executor')::uuid,'{"report":"trusted","crossSigned":true,"backupReadable":true}');
-- A cloud executor holds a lease only for an agent that answers in the cloud (0214).
select atum.matrix_agent_set_answering_mode(current_setting('f.owner')::uuid,current_setting('f.second_agent')::uuid,'cloud','local');
create temporary table second_ready_lease as select atum.cloud_controller_lease(
  '16100000-0000-4000-8000-000000000001',jsonb_build_object(
    'operation','acquire','executorId',current_setting('f.second_executor'),'protocol',3,
    'readiness',jsonb_build_object('runtimeRevision','64d4840438','capabilities','["browser","files","models","shell"]'::jsonb,
      'definitionRevision',7,'agentConversation',true))) r;
select is((select r->>'held' from second_ready_lease),'true','the second agent publishes an affirmative readiness attempt');
update atum_private.matrix_lease_attempts t set attempted_at=l.acquired_at-interval '1 second'
  from atum_private.matrix_executor_leases l where t.executor=current_setting('f.executor')::uuid
    and l.agent=t.agent;
select is(pg_temp.cloud_enrollment()->'conversationReady','false'::jsonb,
  'an affirmative attempt from a second executor and agent cannot ready the first enrollment');
update atum_private.matrix_lease_attempts set attempted_at=clock_timestamp()
  where executor=current_setting('f.executor')::uuid;
select is(pg_temp.cloud_enrollment()->'conversationReady','true'::jsonb,
  'only the first enrollment''s own current-term affirmative attempt restores readiness');
select atum.cloud_enrollment_revoke(current_setting('f.owner')::uuid,
  (select (r->'enrollment'->>'enrollmentId')::uuid from second_enrollment));

with rotated_term as (
  update atum_private.matrix_executor_leases set token=gen_random_uuid(),acquired_at=clock_timestamp()
  where agent=current_setting('f.agent')::uuid and executor=current_setting('f.executor')::uuid
  returning token
) select set_config('f.rotated_token',token::text,true) from rotated_term;
select isnt(current_setting('f.rotated_token'),(select r->>'leaseToken' from ready_lease),
  'the replacement lease has a distinct term token');
select is(pg_temp.cloud_enrollment()->'conversationReady','false'::jsonb,
  'a rotated lease term remains not ready without its own affirmative readiness attempt');

insert into atum_private.cloud_disclosures(kind,version,active) values('owner_reader',1,true);
create temporary table owner_reader as select atum.cloud_owner_reader_enrollment_create(
  current_setting('f.owner')::uuid,'https://authority.test/',jsonb_build_object(
    'requestId',gen_random_uuid(),'kind','owner_reader','ownerDevice','OWNER','disclosureVersion',1)) r;
select is((select r->'enrollment'->'conversationReady' from owner_reader),'false'::jsonb,
  'owner-reader enrollment can never advertise agent-conversation readiness');

select is(atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',jsonb_build_object(
  'operation','release','executorId',current_setting('f.executor'),'protocol',3,
  'leaseToken',current_setting('f.rotated_token'))),'{"held": false}'::jsonb,
  'the exact controller term releases through the unchanged contract');
select is(pg_temp.cloud_enrollment()->'conversationReady','false'::jsonb,
  'readiness closes immediately when the matching lease is released');

select ok(has_function_privilege('service_role','atum.cloud_controller_lease(uuid,jsonb)','EXECUTE'),
  'service role retains the authenticated controller lease boundary');
select ok(not has_function_privilege('authenticated','atum.cloud_controller_lease(uuid,jsonb)','EXECUTE'),
  'ordinary authenticated users cannot advertise controller readiness');
select ok(not has_table_privilege('service_role','atum_private.matrix_lease_attempts','SELECT'),
  'service role cannot read or fabricate the private readiness ledger directly');

select * from finish();
rollback;
