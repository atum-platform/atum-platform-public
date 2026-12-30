begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

select ok(
  not has_function_privilege('service_role','atum_private.matrix_execution_policy_ensure(uuid,uuid)','EXECUTE')
  and not has_function_privilege('service_role','atum_private.matrix_execution_policy_executor_default()','EXECUTE')
  and not has_function_privilege('authenticated','atum_private.matrix_execution_policy_backfill()','EXECUTE'),
  'default creation, executor reconciliation and backfill remain server-private');

select set_config('p361.issuer','https://default-policy.test/'||gen_random_uuid(),true);
select set_config('p361.owner',(atum.matrix_resolve_principal(current_setting('p361.issuer'),'owner')->>'principal'),true);
select set_config('p361.agent1',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('p361.agent1')::uuid,'agent');
insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user,answering_mode)
values(current_setting('p361.owner')::uuid,current_setting('p361.agent1')::uuid,
  current_setting('p361.issuer'),'agent-one','@agent-one:default-policy.test','cloud');

select is((select source||':'||revision from (
  select p->>'source' source,p->>'revision' revision
  from (select atum.matrix_execution_policy_read(current_setting('p361.owner')::uuid,
    current_setting('p361.agent1')::uuid) p) x) y),'saved:1',
  'cloud-answering agent creation writes a saved revision-one policy without an owner step');
select is((select destination_order::text from atum_private.matrix_execution_policies
  where agent=current_setting('p361.agent1')::uuid),'{cloud}',
  'a cloud-answering owner with no Macs stays cloud-first');
select is((select cardinality(disabled) from atum_private.matrix_execution_policies
  where agent=current_setting('p361.agent1')::uuid),0,
  'every default destination starts enabled');
select is((select legacy_answering_mode||':'||answering_mode from atum_private.matrix_execution_policies p
  join atum.matrix_agents m on m.principal=p.agent where p.agent=current_setting('p361.agent1')::uuid),
  'cloud:cloud','default creation records and preserves the current cloud mode');
select ok(atum_private.matrix_execution_policy_lease_gate(
  current_setting('p361.owner')::uuid,current_setting('p361.agent1')::uuid,gen_random_uuid(),
  jsonb_build_object('operation','acquire'),
  jsonb_build_object('runtimeRevision','fffffffffff','capabilities','[]'::jsonb,'definitionRevision',1)) is null,
  'unsupported cloud readiness bypasses policy arbitration for the canonical lease refusal');

create function pg_temp.mac(p_id uuid,p_owner uuid,p_name text,p_created timestamptz)
returns void language plpgsql as $$
declare v_identity bytea:=extensions.gen_random_bytes(91);v_approval bytea:=extensions.gen_random_bytes(91);
begin
  insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
    identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
    matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state,created_at)
  values(p_id,p_owner,p_name,'26.6.2',v_identity,atum_private.key_id(v_identity),v_approval,
    atum_private.key_id(v_approval),'@owner:default-policy.test','MAC-'||replace(p_id::text,'-',''),
    'aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,array['terminal'],array['test-controller'],
    'active',p_created);
end $$;

select pg_temp.mac('36100000-0000-4000-8000-000000000001',current_setting('p361.owner')::uuid,'Mac One','2026-10-01Z');
select is((select revision::text||':'||destination_order::text from atum_private.matrix_execution_policies
  where agent=current_setting('p361.agent1')::uuid),
  '2:{cloud,mac:36100000-0000-4000-8000-000000000001}',
  'a new Mac is appended enabled after the cloud agent current destination');
select is((select answering_mode from atum.matrix_agents where principal=current_setting('p361.agent1')::uuid),
  'cloud','Mac fan-out does not rewrite answering mode');

select set_config('p361.agent2',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('p361.agent2')::uuid,'agent');
insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user)
values(current_setting('p361.owner')::uuid,current_setting('p361.agent2')::uuid,
  current_setting('p361.issuer'),'agent-two','@agent-two:default-policy.test');
insert into atum.assistants(owner_principal,principal,identity_id,display_name,is_default)
values(current_setting('p361.owner')::uuid,current_setting('p361.agent2')::uuid,gen_random_uuid(),'Two',false);
select is((select revision::text||':'||destination_order::text from atum_private.matrix_execution_policies
  where agent=current_setting('p361.agent2')::uuid),
  '1:{mac:36100000-0000-4000-8000-000000000001}',
  'a local agent with one enrolled Mac keeps that Mac first and does not invent cloud eligibility');
select is((select legacy_answering_mode||':'||answering_mode from atum_private.matrix_execution_policies p
  join atum.matrix_agents m on m.principal=p.agent where p.agent=current_setting('p361.agent2')::uuid),
  'local:local','local default creation never forces the compatibility mode to cloud');

update atum_private.matrix_execution_policies
set disabled=array['mac:36100000-0000-4000-8000-000000000001']
where agent=current_setting('p361.agent2')::uuid;
select pg_temp.mac('36100000-0000-4000-8000-000000000002',current_setting('p361.owner')::uuid,'Mac Two','2026-10-02Z');
select is((select destination_order::text from atum_private.matrix_execution_policies
  where agent=current_setting('p361.agent1')::uuid),
  '{cloud,mac:36100000-0000-4000-8000-000000000001,mac:36100000-0000-4000-8000-000000000002}',
  'Mac enrollment fans out at the end of the cloud agent policy');
select is((select destination_order::text from atum_private.matrix_execution_policies
  where agent=current_setting('p361.agent2')::uuid),
  '{mac:36100000-0000-4000-8000-000000000001,mac:36100000-0000-4000-8000-000000000002}',
  'Mac enrollment appends at the end of the local agent policy');
select is((select disabled::text||':'||(destination_order[2]=any(disabled))::text
  from atum_private.matrix_execution_policies where agent=current_setting('p361.agent2')::uuid),
  '{mac:36100000-0000-4000-8000-000000000001}:false',
  'fan-out preserves an explicit older disable while the new Mac starts enabled');
select is(atum_private.matrix_execution_policy_ensure(current_setting('p361.owner')::uuid,
  current_setting('p361.agent1')::uuid),'unchanged','ensure is idempotent when the invariant already holds');

-- Simulate pre-0361 rows. Agent three has a live Mac-two executor, agent four
-- has authoritative Mac-two placement despite a stale cloud compatibility mode,
-- and agent five is ambiguous local state with two Macs and must be deferred.
-- Finish the usable identity fixture before altering unrelated legacy triggers.
set constraints all immediate;
set constraints all deferred;
alter table atum.assistants disable trigger matrix_execution_policy_default_assistant;
alter table atum.matrix_agents disable trigger matrix_execution_policy_default_agent;
alter table atum.matrix_executors disable trigger matrix_execution_policy_default_executor;

select set_config('p361.agent3',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('p361.agent3')::uuid,'agent');
insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user)
values(current_setting('p361.owner')::uuid,current_setting('p361.agent3')::uuid,
  current_setting('p361.issuer'),'agent-three','@agent-three:default-policy.test');
insert into atum.assistants(owner_principal,principal,identity_id,display_name,is_default)
values(current_setting('p361.owner')::uuid,current_setting('p361.agent3')::uuid,gen_random_uuid(),'Three',false);
select set_config('p361.executor3',gen_random_uuid()::text,true);
select set_config('p361.begin3',atum.matrix_local_executor_begin(current_setting('p361.owner')::uuid,
  current_setting('p361.executor3')::uuid,'enroll',current_setting('p361.agent3')::uuid,
  (select matrix_device_id from atum_private.device_services
    where device_service_id='36100000-0000-4000-8000-000000000002'))::text,true);
select ok(atum.matrix_executor_finish(current_setting('p361.owner')::uuid,
  current_setting('p361.executor3')::uuid,(current_setting('p361.begin3')::jsonb->>'operationId')::uuid,
  'CurrentMacThree',clock_timestamp()+interval '1 hour'),'the pre-0361 local executor becomes active');

select set_config('p361.agent4',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('p361.agent4')::uuid,'agent');
insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user,answering_mode)
values(current_setting('p361.owner')::uuid,current_setting('p361.agent4')::uuid,
  current_setting('p361.issuer'),'agent-four','@agent-four:default-policy.test','cloud');
insert into atum.assistants(owner_principal,principal,identity_id,display_name,is_default)
values(current_setting('p361.owner')::uuid,current_setting('p361.agent4')::uuid,gen_random_uuid(),'Four',false);
insert into atum_private.agent_home_placements(home_id,owner_principal,agent_principal,location_kind,
  location_device_service_id,home_epoch,placement_revision,selected_generation,rollback_floor_generation)
values(gen_random_uuid(),current_setting('p361.owner')::uuid,current_setting('p361.agent4')::uuid,'mac',
  '36100000-0000-4000-8000-000000000002',1,1,1,1);

select set_config('p361.agent5',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('p361.agent5')::uuid,'agent');
insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user)
values(current_setting('p361.owner')::uuid,current_setting('p361.agent5')::uuid,
  current_setting('p361.issuer'),'agent-five','@agent-five:default-policy.test');
insert into atum.assistants(owner_principal,principal,identity_id,display_name,is_default)
values(current_setting('p361.owner')::uuid,current_setting('p361.agent5')::uuid,gen_random_uuid(),'Five',false);

alter table atum.matrix_executors enable trigger matrix_execution_policy_default_executor;
alter table atum.matrix_agents enable trigger matrix_execution_policy_default_agent;
-- Finish the usable identity fixture before altering unrelated legacy triggers.
set constraints all immediate;
set constraints all deferred;
alter table atum.assistants enable trigger matrix_execution_policy_default_assistant;

-- An explicit saved policy is append-only: no default logic may reorder it or
-- reinterpret its legacy local mode, even when its chosen cloud entry is disabled.
update atum_private.matrix_execution_policies
set destination_order=array['cloud'],disabled=array['cloud'],revision=7
where agent=current_setting('p361.agent2')::uuid;

select is(atum_private.matrix_execution_policy_backfill(),3::bigint,
  'backfill updates the explicit policy and creates only the two representable missing policies');
select is((select revision::text||':'||destination_order::text||':'||disabled::text
  from atum_private.matrix_execution_policies where agent=current_setting('p361.agent2')::uuid),
  '8:{cloud,mac:36100000-0000-4000-8000-000000000001,mac:36100000-0000-4000-8000-000000000002}:{cloud}',
  'an explicit existing policy is never reordered and only missing Macs are appended');
select is((select answering_mode from atum.matrix_agents where principal=current_setting('p361.agent2')::uuid),
  'local','append-only repair does not force the explicit policy agent to cloud');
select is((select destination_order::text from atum_private.matrix_execution_policies
  where agent=current_setting('p361.agent3')::uuid),
  '{mac:36100000-0000-4000-8000-000000000002,mac:36100000-0000-4000-8000-000000000001}',
  'local backfill keeps the live current Mac first and appends the other owner Mac');
select is((select legacy_answering_mode||':'||answering_mode from atum_private.matrix_execution_policies p
  join atum.matrix_agents m on m.principal=p.agent where p.agent=current_setting('p361.agent3')::uuid),
  'local:local','local backfill preserves both legacy and roster answering state');
select is((select destination_order::text from atum_private.matrix_execution_policies
  where agent=current_setting('p361.agent4')::uuid),
  '{mac:36100000-0000-4000-8000-000000000002,mac:36100000-0000-4000-8000-000000000001,cloud}',
  'authoritative Mac placement stays first, other Macs follow, and eligible cloud is last');
select is((select answering_mode from atum.matrix_agents where principal=current_setting('p361.agent4')::uuid),
  'cloud','placement-derived default order does not rewrite the roster compatibility state');
select is((select count(*) from atum_private.matrix_execution_policies
  where agent=current_setting('p361.agent5')::uuid),0::bigint,
  'ambiguous legacy-local state is deferred instead of guessing a Mac and changing execution');
select is(atum_private.matrix_execution_policy_backfill(),0::bigint,
  'repeat backfill is idempotent and leaves unrepresentable legacy-local state deferred');

-- Exact regression for 0132's pre-device-service executor: saving a cloud-only
-- policy here would make its next claim fail matrix_denied/not_preferred.
select set_config('p361.other',(atum.matrix_resolve_principal(current_setting('p361.issuer'),'other')->>'principal'),true);
select set_config('p361.other_agent',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('p361.other_agent')::uuid,'agent');
insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user)
values(current_setting('p361.other')::uuid,current_setting('p361.other_agent')::uuid,
  current_setting('p361.issuer'),'other-agent','@other-agent:default-policy.test');
select set_config('p361.other_executor',gen_random_uuid()::text,true);
select set_config('p361.other_begin',atum.matrix_agent_executor_begin(
  current_setting('p361.other')::uuid,current_setting('p361.other_agent')::uuid,
  current_setting('p361.other_executor')::uuid,'enroll')::text,true);
select ok(atum.matrix_executor_finish(current_setting('p361.other')::uuid,
  current_setting('p361.other_executor')::uuid,(current_setting('p361.other_begin')::jsonb->>'operationId')::uuid,
  'LegacyLocalOther',clock_timestamp()+interval '1 hour'),'the legacy local executor becomes active');
select is((select count(*) from atum_private.matrix_execution_policies
  where agent=current_setting('p361.other_agent')::uuid),0::bigint,
  'an unmapped legacy-local executor remains on the legacy path instead of receiving a cloud-only policy');
select lives_ok(format($q$select atum.matrix_invocation(%L,jsonb_build_object(
  'operation','claim','roomId','!legacy361:test','eventId','$legacy361','requestHash',repeat('a',64),
  'senderDevice','owner-361','executorId',%L))$q$,
  current_setting('p361.other'),current_setting('p361.other_executor')),
  'the deferred legacy-local executor can still claim after 0361');

select set_config('p361.no_agent_owner',(atum.matrix_resolve_principal(current_setting('p361.issuer'),'no-agent')->>'principal'),true);
select pg_temp.mac('36100000-0000-4000-8000-000000000003',current_setting('p361.no_agent_owner')::uuid,'Other Mac','2026-10-03Z');
select is((select count(*) from atum_private.matrix_execution_policies
  where owner=current_setting('p361.no_agent_owner')::uuid),0::bigint,
  'a Mac enrollment cannot create a policy without an owned active agent');
select is((select count(*) from atum_private.matrix_execution_policies
  where owner=current_setting('p361.owner')::uuid and destination_order @> array['mac:36100000-0000-4000-8000-000000000003']),0::bigint,
  'another owner Mac never enters these policies');

select * from finish();
rollback;
