begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql

-- The fixture's agent (default assistant) is active/trusted with a live cloud executor and
-- no definition row yet.
select set_config('f.assistant',(select id::text from atum.assistants where principal=current_setting('f.agent')::uuid),true);
create function pg_temp.definition() returns jsonb language sql as $$
  select atum.cloud_controller_definition('16100000-0000-4000-8000-000000000001',
    current_setting('f.executor')::uuid,repeat('c',64)) $$;
create function pg_temp.soul(expected bigint,soul text) returns jsonb language sql as $$
  select atum.cloud_controller_definition_soul('16100000-0000-4000-8000-000000000001',
    current_setting('f.executor')::uuid,repeat('c',64),expected,soul) $$;

-- Read: one closed envelope, bound to the executor's agent.
select is((select array_agg(k order by k) from jsonb_object_keys(pg_temp.definition()) k),
  array['agentPrincipal','definition','definitionRevision','executorId'],'the read envelope has exactly four keys');
select is(pg_temp.definition()->>'executorId',current_setting('f.executor'),'the envelope names the executor');
select is(pg_temp.definition()->>'agentPrincipal',current_setting('f.agent'),'the envelope names the bound agent');
select is(pg_temp.definition()->'definition','null'::jsonb,'no definition yet reads as null');
select is(pg_temp.definition()->'definitionRevision','0'::jsonb,'and revision 0');

-- Authority: only the controller credential that holds the executor.
select throws_ok($$select atum.cloud_controller_definition('16100000-0000-4000-8000-000000000001',
  current_setting('f.executor')::uuid,repeat('d',64))$$,'P0001','matrix_denied','a wrong credential cannot read');
select throws_ok($$select atum.cloud_controller_definition_soul('16100000-0000-4000-8000-000000000001',
  current_setting('f.executor')::uuid,repeat('d',64),0,'Be brief.')$$,'P0001','matrix_denied','a wrong credential cannot write');
select throws_ok($$select atum.cloud_controller_definition('16100000-0000-4000-8000-000000000001',
  gen_random_uuid(),repeat('c',64))$$,'P0001','matrix_denied','an executor the controller does not hold is refused');

-- Never wipe, never oversize.
select throws_ok($$select pg_temp.soul(0,'')$$,'P0001','matrix_invalid','empty instructions are refused');
select throws_ok($$select pg_temp.soul(0,E' \t\n\r ')$$,'P0001','matrix_invalid','whitespace-only instructions are refused');
select throws_ok($$select pg_temp.soul(0,U&'\00A0\3000\FEFF\2028')$$,'P0001','matrix_invalid','Unicode-space-only instructions are refused');
select throws_ok($$select pg_temp.soul(0,repeat('é',32769))$$,'P0001','matrix_invalid','more than 65536 UTF-8 bytes is refused');
select throws_ok($$select pg_temp.soul(-1,'Be brief.')$$,'P0001','matrix_invalid','a negative revision is refused');
select throws_ok($$select pg_temp.soul(null,'Be brief.')$$,'P0001','matrix_invalid','a missing revision is refused');
select is((select count(*)::int from atum_private.assistant_definitions where assistant_id=current_setting('f.assistant')::uuid),0,
  'nothing refused wrote a definition');

-- First write creates the card's portable defaults with the agent's text.
create temporary table first_write as select pg_temp.soul(0,'Be brief.') r;
select is((select r->'definitionRevision' from first_write),'1'::jsonb,'the first write is revision 1');
select is((select r->'definition' from first_write),
  '{"schema_version":1,"soul":"Be brief.","model_alias":"nguyet-thuc","reasoning":null,"skills":[]}'::jsonb,
  'a missing definition is created from the card defaults');
select is((select r from first_write),pg_temp.definition(),'the write returns what a read returns');
select is((select (r->>'definitionRevision')::bigint from first_write),
  (select definition_revision from atum.assistants where id=current_setting('f.assistant')::uuid),'the platform record moved with it');

-- Replays are no-ops (the card's same-values rule), at the current and the previous revision.
select is(pg_temp.soul(1,'Be brief.')->'definitionRevision','1'::jsonb,'the same text at the current revision is a no-op');
select is(pg_temp.soul(0,'Be brief.')->'definitionRevision','1'::jsonb,'a retried first write is a no-op');
select ok(pg_temp.soul(0,'Be kind.') ? 'error','a different text at an old revision is not applied');

-- The owner's card changes the model, reasoning and avatar.
create temporary table identity_before as select identity_revision i,display_name n,avatar v
  from atum.assistants where id=current_setting('f.assistant')::uuid;
select lives_ok($$select atum.matrix_write_agent_definition(current_setting('f.owner')::uuid,current_setting('f.assistant')::uuid,
  1,(select i from identity_before),(select n from identity_before),'🦉',
  '{"schema_version":1,"soul":"Owner text.","model_alias":"nhat-thuc","reasoning":{"enabled":true,"effort":"high"},"skills":[]}')$$,
  'the card writes revision 2');

-- A write fenced at the revision before the card's edit loses: the card wins.
select is(pg_temp.soul(1,'Agent text.'),'{"error":"revision_conflict","definitionRevision":2}'::jsonb,
  'a stale agent write returns the conflict and the current revision');
select is(pg_temp.definition()->'definition'->>'soul','Owner text.','the card text stands');

-- At the current revision only the instructions change.
create temporary table owner_state as select identity_revision i,display_name n,avatar v
  from atum.assistants where id=current_setting('f.assistant')::uuid;
create temporary table agent_write as select pg_temp.soul(2,'Answer in Vietnamese.') r;
select is((select r->'definitionRevision' from agent_write),'3'::jsonb,'the agent write bumps the revision once');
select is((select r->'definition' from agent_write),
  '{"schema_version":1,"soul":"Answer in Vietnamese.","model_alias":"nhat-thuc","reasoning":{"enabled":true,"effort":"high"},"skills":[]}'::jsonb,
  'model, reasoning and skills are kept exactly');
select is((select (identity_revision,display_name,avatar)::text from atum.assistants where id=current_setting('f.assistant')::uuid),
  (select (i,n,v)::text from owner_state),'name, avatar and identity revision are unchanged');
select is((select definition from atum_private.assistant_definitions where assistant_id=current_setting('f.assistant')::uuid)->>'soul',
  'Answer in Vietnamese.','there is one copy, the card''s record');
select is(pg_temp.soul(3,repeat('é',32768))->'definitionRevision','4'::jsonb,'exactly 65536 UTF-8 bytes is accepted');

-- A retired agent is missing, checked before the executor that retiring stopped.
select set_config('f.retire_request','21300000-0000-4000-8000-000000000001',true);
create temporary table retire_request as select atum.matrix_agent_create_begin(
  current_setting('f.owner')::uuid,current_setting('f.retire_request')::uuid,'Retiring Agent') r;
create temporary table retire_agent as select atum.matrix_agent_create_finish(
  current_setting('f.owner')::uuid,current_setting('f.retire_request')::uuid,
  'https://authority.test/','retiring-agent','@'||(r->>'username')||':authority.test') r from retire_request;
create temporary table retire_enrollment as select atum.cloud_enrollment_create(
  current_setting('f.owner')::uuid,jsonb_build_object('requestId','21300000-0000-4000-8000-000000000002',
    'kind','cloud','agentPrincipal',(select r->'agent'->>'principal' from retire_agent),'ownerDevice','OWNER','disclosureVersion',1)) r;
select set_config('f.retire_executor',(select r->'enrollment'->>'executorId' from retire_enrollment),true);
create temporary table retire_session as select atum.cloud_controller_session_begin(
  '16100000-0000-4000-8000-000000000001',current_setting('f.retire_executor')::uuid,repeat('c',64),'create') r;
select ok(atum.cloud_controller_session_finish('16100000-0000-4000-8000-000000000001',
  current_setting('f.retire_executor')::uuid,repeat('c',64),(select (r->>'operationId')::uuid from retire_session),
  'RetireSession',clock_timestamp()+interval '30 minutes'),'the second agent has a session');
select atum.cloud_enrollment_trust('16100000-0000-4000-8000-000000000001',current_setting('f.retire_executor')::uuid,
  '{"report":"trusted","crossSigned":false,"backupReadable":false}');
select is(atum.cloud_controller_definition('16100000-0000-4000-8000-000000000001',
  current_setting('f.retire_executor')::uuid,repeat('c',64))->>'agentPrincipal',
  (select r->'agent'->>'principal' from retire_agent),'the live second agent reads its own definition');
select is(atum.cloud_controller_definition('16100000-0000-4000-8000-000000000001',
  current_setting('f.retire_executor')::uuid,repeat('c',64))->'definition','null'::jsonb,
  'and not the first agent''s instructions');
select lives_ok($$select atum.matrix_agent_retire(current_setting('f.owner')::uuid,
  (select id from atum.assistants where principal=(select (r->'agent'->>'principal')::uuid from retire_agent)))$$,'the owner retires it');
select throws_ok($$select atum.cloud_controller_definition('16100000-0000-4000-8000-000000000001',
  current_setting('f.retire_executor')::uuid,repeat('c',64))$$,'P0001','matrix_not_found','a retired agent cannot be read');
select throws_ok($$select atum.cloud_controller_definition_soul('16100000-0000-4000-8000-000000000001',
  current_setting('f.retire_executor')::uuid,repeat('c',64),0,'Still here.')$$,'P0001','matrix_not_found','a retired agent cannot be written');

-- Another live controller, with its own valid credential, holds neither agent's executor.
insert into atum_private.cloud_controllers(id,active,capacity) values('21300000-0000-4000-8000-000000000010',true,2);
insert into atum_private.cloud_controller_credentials(controller,digest) values('21300000-0000-4000-8000-000000000010',repeat('e',64));
select throws_ok($$select atum.cloud_controller_definition('21300000-0000-4000-8000-000000000010',
  current_setting('f.executor')::uuid,repeat('e',64))$$,'P0001','matrix_denied','another controller cannot read the executor');
select throws_ok($$select atum.cloud_controller_definition_soul('21300000-0000-4000-8000-000000000010',
  current_setting('f.executor')::uuid,repeat('e',64),4,'Hijack.')$$,'P0001','matrix_denied','another controller cannot write the executor');
select throws_ok($$select atum.cloud_controller_definition('16100000-0000-4000-8000-000000000001',
  current_setting('f.executor')::uuid,repeat('e',64))$$,'P0001','matrix_denied','another controller''s credential does not open this controller');
select is(pg_temp.definition()->'definition'->>'soul',repeat('é',32768),'the refused writes changed nothing');

-- An expired executor holds no authority.
update atum.matrix_executors set expires_at=clock_timestamp()-interval '1 second' where id=current_setting('f.executor')::uuid;
select throws_ok($$select pg_temp.definition()$$,'P0001','matrix_denied','an expired executor cannot read');
select throws_ok($$select pg_temp.soul(4,'Late.')$$,'P0001','matrix_denied','an expired executor cannot write');

-- Service role only.
select ok(has_function_privilege('service_role','atum.cloud_controller_definition(uuid,uuid,text)','EXECUTE')
  and has_function_privilege('service_role','atum.cloud_controller_definition_soul(uuid,uuid,text,bigint,text)','EXECUTE'),
  'the server can call both');
select ok(not has_function_privilege('authenticated','atum.cloud_controller_definition(uuid,uuid,text)','EXECUTE')
  and not has_function_privilege('anon','atum.cloud_controller_definition_soul(uuid,uuid,text,bigint,text)','EXECUTE')
  and not has_function_privilege('service_role','atum_private.cloud_controller_assistant(uuid,uuid,text)','EXECUTE'),
  'nobody else can');

select * from finish();
rollback;
