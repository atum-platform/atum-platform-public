-- 0330: the controller bind records the canonical room for a live cloud agent that has no
-- phone/sign-up lifecycle row (the production follow-up-sweep case).
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

-- Minimal cloud owner/controller fixture, the same shape as 0312's.
insert into atum.cloud_trial_offers(
  version,disclosure_version,enabled,model_alias,model_micro_protons,compute_seconds,concurrent_tasks)
values(161,1,true,'default',3000,120,1);
insert into atum_private.cloud_disclosures(kind,version,active) values('cloud',1,true);
insert into atum_private.cloud_controllers(id,active,capacity)
values('33000000-0000-4000-8000-000000000001',true,2);
insert into atum_private.cloud_controller_credentials(controller,digest)
values('33000000-0000-4000-8000-000000000001',repeat('b',64));
insert into atum_private.cloud_runtime_revisions(revision,capabilities,definition_revision,active)
values('64d4840439','["browser","files","models","shell"]',7,true);
insert into atum_private.cloud_dispatch_policy(model_ceiling_micro_protons,compute_seconds,aliases)
values(600,60,'["default"]');
select set_config('g.owner',atum.matrix_resolve_principal(
  'https://authority.test/','01JDRVCMPNXQ7R8S9T0V2W3X5Z')->>'principal',true);
select set_config('g.agent',atum.matrix_assign_agent(current_setting('g.owner')::uuid,
  'https://authority.test/','bind-agent','@bind-agent:authority.test')::text,true);
select atum.cloud_trial_decide(
  current_setting('g.owner')::uuid,gen_random_uuid(),'accept',161,1);
create temporary table bind_enrollment as select atum.cloud_enrollment_create(
  current_setting('g.owner')::uuid,jsonb_build_object(
    'requestId',gen_random_uuid(),'kind','cloud','agentPrincipal',current_setting('g.agent'),
    'ownerDevice','OWNER','disclosureVersion',1)) r;
select set_config('g.executor',(select r->'enrollment'->>'executorId' from bind_enrollment),true);

-- No phone/sign-up lifecycle row is created by the enrollment path above.
select is((select count(*) from atum_private.mobile_agent_lifecycle_requests
  where owner=current_setting('g.owner')::uuid),0::bigint,
  'the agent has no lifecycle row, the production case');

create or replace function pg_temp.roster_room(p_owner uuid,p_agent uuid) returns jsonb
language sql as $$
  select item->'roomId' from jsonb_array_elements(atum.matrix_agents_projection(p_owner)) item
  where item->>'principal'=p_agent::text;
$$;
select is(pg_temp.roster_room(current_setting('g.owner')::uuid,current_setting('g.agent')::uuid),'null'::jsonb,
  'before the bind the roster says explicit null');

-- The controller binds the direct owner-and-agent room it validated; the enrollment is the authority.
select is(atum.cloud_controller_agent_lifecycle_room(
  '33000000-0000-4000-8000-000000000001',current_setting('g.executor')::uuid,
  repeat('b',64),'!bind:authority.test')->>'roomId','!bind:authority.test',
  'a live cloud enrollment with no lifecycle row binds its direct room');
select is(pg_temp.roster_room(current_setting('g.owner')::uuid,current_setting('g.agent')::uuid),
  to_jsonb('!bind:authority.test'::text),'GET /agents carries the bound room as roomId');
select is((select room_id from atum_private.canonical_rooms
  where owner=current_setting('g.owner')::uuid and agent=current_setting('g.agent')::uuid),
  '!bind:authority.test','the canonical row the follow-up sweep claim reads is recorded');
select is((select count(*) from atum_private.mobile_agent_lifecycle_requests
  where owner=current_setting('g.owner')::uuid),0::bigint,
  'the bind does not invent a lifecycle row');

-- Idempotent, and a different room can never replace the recorded mapping (moves stay deferred).
select is(atum.cloud_controller_agent_lifecycle_room(
  '33000000-0000-4000-8000-000000000001',current_setting('g.executor')::uuid,
  repeat('b',64),'!bind:authority.test')->>'roomId','!bind:authority.test','an exact replay still answers');
select is(atum.cloud_controller_agent_lifecycle_room(
  '33000000-0000-4000-8000-000000000001',current_setting('g.executor')::uuid,
  repeat('b',64),'!other:authority.test')->>'roomId','!other:authority.test','the route still answers a bound room');
select is((select room_id from atum_private.canonical_rooms
  where owner=current_setting('g.owner')::uuid and agent=current_setting('g.agent')::uuid),
  '!bind:authority.test','the first mapping stays');

-- Only the executor's own live enrollment, under the current controller credential, may bind.
select throws_ok(format($q$select atum.cloud_controller_agent_lifecycle_room(
  '33000000-0000-4000-8000-000000000001',%L::uuid,%L,'!evil:authority.test')$q$,
  current_setting('g.executor'),repeat('a',64)),
  'matrix_denied','the wrong controller credential cannot bind');
select throws_ok(format($q$select atum.cloud_controller_agent_lifecycle_room(
  '33000000-0000-4000-8000-000000000001',gen_random_uuid(),%L,'!evil:authority.test')$q$,
  repeat('b',64)),
  'matrix_denied','an executor with no live enrollment cannot bind');
select throws_ok(format($q$select atum.cloud_controller_agent_lifecycle_room(
  '33000000-0000-4000-8000-000000000001',%L::uuid,%L,'not-a-room')$q$,
  current_setting('g.executor'),repeat('b',64)),
  'matrix_invalid','the room grammar is still enforced');

-- 0312's helper stays the one-shot repair for lifecycle-bound rooms.
select ok(has_function_privilege('service_role','atum_private.canonical_agent_rooms_from_lifecycle()','EXECUTE'),
  'the lifecycle repair helper remains service-only executable');

select * from finish();
rollback;
