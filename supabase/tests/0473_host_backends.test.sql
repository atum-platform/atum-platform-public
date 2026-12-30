\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir fixtures/0465_hermes_chats.seed.sql

-- Run one statement the way production does (the Shell's service_role), returning text or the error.
create function pg_temp.svc(p_sql text) returns text language plpgsql as $$
declare r text; v_state text; v_msg text; v_detail text;
begin
  set local role service_role;
  begin execute p_sql into r;
  exception when others then
    get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text,v_detail=pg_exception_detail;
    reset role; return 'ERR:'||v_state||':'||v_msg||coalesce(':'||nullif(v_detail,''),'');
  end;
  reset role; return r;
end $$;
select set_config('t.pid',repeat('a',64),true);
create function pg_temp.hostbody(p_credential text,p_extra jsonb default '{}') returns jsonb language sql as $$
  select jsonb_build_object('executorId',current_setting('ch.agent'),'processCredentialId',current_setting('t.pid'),'operationId','operation-1',
    'owner',current_setting('ch.owner'),'agent',current_setting('ch.agent'),'generation',1)||p_extra $$;
create function pg_temp.files(p_credential text,p_extra jsonb) returns jsonb language sql as $$
  select (pg_temp.svc(format('select atum.agent_runtime_file_operation(%L,%L::jsonb)::text',p_credential,pg_temp.hostbody(p_credential,p_extra))))::jsonb $$;
create function pg_temp.files_err(p_credential text,p_extra jsonb) returns text language sql as $$
  select pg_temp.svc(format('select atum.agent_runtime_file_operation(%L,%L::jsonb)::text',p_credential,pg_temp.hostbody(p_credential,p_extra))) $$;

create function pg_temp.lk(a text,pat text,msg text) returns text language sql as $$ select ok(a like pat,msg) $$;
select has_function('atum','agent_runtime_file_operation','host Drive branch exists');
select hasnt_function('atum','agent_runtime_google_failed','the unused privileged Google failure writer is absent');
select ok(has_function_privilege('service_role','atum.agent_runtime_file_operation(text,jsonb)','EXECUTE')
  and has_function_privilege('service_role','atum.agent_runtime_google_prepare(text)','EXECUTE')
  and has_function_privilege('service_role','atum.agent_runtime_google_confirm(text,bigint)','EXECUTE')
  and has_function_privilege('service_role','atum.agent_runtime_agent_profiles(text,jsonb)','EXECUTE'),'the Shell role can call every host backend function');
select ok(not has_function_privilege('authenticated','atum.agent_runtime_file_operation(text,jsonb)','EXECUTE')
  and not has_function_privilege('anon','atum.agent_runtime_google_prepare(text)','EXECUTE')
  and not has_function_privilege('atum_drive_ingress','atum.agent_runtime_file_operation(text,jsonb)','EXECUTE')
  and not has_function_privilege('authenticated','atum.agent_runtime_agent_profiles(text,jsonb)','EXECUTE'),'no client or Drive-host role calls them');
select ok(not has_function_privilege('service_role','atum_private.agent_runtime_file_operation(text,jsonb)','EXECUTE')
  and not has_function_privilege('service_role','atum_private.agent_runtime_host_term(text)','EXECUTE'),'the inner functions stay private');

-- The Drive mapping, the owner's workspace grant and a Google connection.
insert into atum_private.drive_mappings(principal,issuer,subject,opencloud_user_id,personal_space_id,state,provisioned_at)
 values(current_setting('ch.owner')::uuid,'https://chats.invalid/','01JDRVCMPNXQ7R8S9T0V2W3X4Y','DriveUser-473','storage$personal','active',now());
select set_config('t.grant',atum.cloud_workspace_grant_request(current_setting('ch.owner')::uuid,
  jsonb_build_object('agentPrincipal',current_setting('ch.agent')))->>'grantId',true);

-- ── Drive: legacy branch unchanged, host branch shares its body ───────────────────────
select is((select md5(prosrc) from pg_proc where oid='atum_private.cloud_workspace_operation(uuid,text,uuid,jsonb)'::regprocedure),
  '630600df5d8122d021b980d4f55790e7','the controller branch is 0438''s exact body');
select is((select substring(prosrc from '-- 5\. The grant.*$') from pg_proc where oid='atum_private.agent_runtime_file_operation(text,jsonb)'::regprocedure),
  (select substring(prosrc from '-- 5\. The grant.*$') from pg_proc where oid='atum_private.cloud_workspace_operation(uuid,text,uuid,jsonb)'::regprocedure),
  'the host branch runs 0438''s grant, task and commit logic unchanged');

select is(pg_temp.files(current_setting('ch.credential'),'{"operation":"ws_grant"}')-'createdAt',
  jsonb_build_object('state','pending','grantId',current_setting('t.grant'),'agentPrincipal',current_setting('ch.agent'),'label',
    (select label from atum_private.cloud_workspace_grants where grant_id=current_setting('t.grant')::uuid)),
  'a Hermes agent finds its grant with only its process bearer');
select set_config('t.task',gen_random_uuid()::text,true);
create function pg_temp.task(p_op text,p_extra jsonb default '{}',p_cred text default current_setting('ch.credential')) returns jsonb language sql as $$
  select pg_temp.files(p_cred,jsonb_build_object('operation',p_op,'grantId',current_setting('t.grant'),'taskId',current_setting('t.task'))||p_extra) $$;
create function pg_temp.task_err(p_op text,p_extra jsonb default '{}',p_cred text default current_setting('ch.credential')) returns text language sql as $$
  select pg_temp.files_err(p_cred,jsonb_build_object('operation',p_op,'grantId',current_setting('t.grant'),'taskId',current_setting('t.task'))||p_extra) $$;
create temporary table m1 as select pg_temp.task('ws_manifest') r;
select is((select r->>'state' from m1),'active','the manifest is authorised under the process term');
select is((select r->'authorization'->>'leaseGeneration' from m1),'1','the term generation is the runtime generation');
select ok((select r->'authorization'->'invocationId'='null'::jsonb and r->'authorization'->>'principal'=current_setting('ch.owner')
    and r->'authorization'->>'agent'=current_setting('ch.agent') from m1),'the authorization names the bearer''s owner and agent, with no invocation');
select ok((select lease_generation=1 and lease_token_hash=atum_private.b64u(decode(repeat('a',64),'hex'))
    and executor=current_setting('ch.agent')::uuid and agent_principal=current_setting('ch.agent')::uuid
    from atum_private.cloud_workspace_tasks where task_id=current_setting('t.task')::uuid),
  'the task is bound to the generation and the credential digest in the existing columns');
select is(pg_temp.task_err('ws_manifest','{}'::jsonb,'not-a-credential'),'ERR:P0001:runtime_credential_denied','an unknown bearer is refused');
select pg_temp.lk(pg_temp.svc(format('select atum.agent_runtime_file_operation(%L,%L::jsonb)::text',current_setting('ch.credential'),
  pg_temp.hostbody(current_setting('ch.credential'),jsonb_build_object('operation','ws_manifest','grantId',current_setting('t.grant'),
    'taskId',gen_random_uuid())||jsonb_build_object('owner',current_setting('ch.agent'))))),'ERR:42501:matrix_denied%','a body naming another owner is refused');
select is(pg_temp.files_err(current_setting('ch.credential'),jsonb_build_object('operation','ws_manifest','grantId',current_setting('t.grant'),
  'taskId',gen_random_uuid(),'processCredentialId','not-a-digest')),'ERR:P0001:matrix_invalid:invalid','a process credential that is not a digest is invalid');
select pg_temp.lk(pg_temp.files_err(current_setting('ch.credential'),jsonb_build_object('operation','ws_manifest','grantId',current_setting('t.grant'),
  'taskId',gen_random_uuid(),'generation',2)),'ERR:42501:matrix_denied%','a body naming another generation is refused');
select is(pg_temp.files_err(current_setting('ch.credential'),jsonb_build_object('operation','ws_manifest','grantId',current_setting('t.grant'),
  'taskId',gen_random_uuid(),'leaseToken',gen_random_uuid())),'ERR:P0001:matrix_invalid:invalid','a lease token has no place in the host form');
select is(pg_temp.files_err(current_setting('ch.credential'),jsonb_build_object('operation','ws_unknown')),'ERR:P0001:matrix_invalid:invalid','an unknown operation is invalid');

select is(pg_temp.task('ws_place',jsonb_build_object('step','activate','resource',
  jsonb_build_object('storage','storage','space','personal','opaque','ws-node')))->>'state','active','the folder is activated');
select set_config('t.art',gen_random_uuid()::text,true);
select is(pg_temp.task('ws_stage',jsonb_build_object('artifactId',current_setting('t.art'),'sha256',repeat('a',64),'size',10))->>'state','active','an artifact is staged');
create temporary table c1 as select pg_temp.task('ws_commit',jsonb_build_object('inputManifestHash',repeat('9',64),'dependencies','[]'::jsonb,
  'placements',jsonb_build_array(jsonb_build_object('path','brief.md','mode','create','baseEtag',null,'artifactId',current_setting('t.art'),'sha256',repeat('a',64))))) r;
select is((select r->>'state' from c1),'active','the commit is admitted');
select is(pg_temp.task('ws_place',jsonb_build_object('step','guard','admissionId',(select r->>'admissionId' from c1)))->>'state','active','a write is guarded');
select is(pg_temp.task('ws_place',jsonb_build_object('step','finish','admissionId',(select r->>'admissionId' from c1),'result',
  jsonb_build_object('result','committed','dependencyCheck',jsonb_build_object('at',1,'changed','[]'::jsonb),'outputs',jsonb_build_array(
    jsonb_build_object('path','brief.md','state','placed','placed',jsonb_build_object('resource',jsonb_build_object('storage','storage','space','personal','opaque','n1'),'etag','"e1"'),'siblingPath',null)))))->>'state',
  'recorded','the outcome is recorded');
select is(pg_temp.task('ws_place',jsonb_build_object('step','record','recordSha256',repeat('c',64),'summary',
  jsonb_build_object('result','committed','inputManifestHash',repeat('9',64),'outputs',jsonb_build_array(jsonb_build_object('path','brief.md','state','placed')))))->>'state',
  'active','the transaction manifest is admitted');
select is((select state from atum_private.cloud_workspace_tasks where task_id=current_setting('t.task')::uuid),'committed','the task is committed');

-- A second task, then a fresh process start: the old term is a stale term, never the new bearer's.
select set_config('t.task',gen_random_uuid()::text,true);
select is(pg_temp.task('ws_manifest')->>'state','active','a second task opens');
select set_config('t.pid',repeat('b',64),true);
select set_config('ch.credential2',atum.agent_runtime_start('46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',repeat('a',64),current_setting('ch.agent')::uuid,'owner',1)->>'credential',true);
select is(pg_temp.task_err('ws_manifest'),'ERR:P0001:runtime_credential_denied','the replaced process bearer is refused');
select is(pg_temp.task('ws_stage',jsonb_build_object('artifactId',gen_random_uuid(),'sha256',repeat('a',64),'size',1),current_setting('ch.credential2'))->>'reason','stale_term',
  'a new process (its own credential digest) cannot use the old process''s task');
-- Another generation or the controller path: refused before any Drive identity is read.
update atum_private.agent_runtime set generation=2;
select is(pg_temp.task_err('ws_manifest','{}'::jsonb,current_setting('ch.credential2')),'ERR:55000:runtime_stale','a superseded generation is refused');
update atum_private.agent_runtime set generation=1,runtime='controller';
select is(pg_temp.task_err('ws_manifest','{}'::jsonb,current_setting('ch.credential2')),'ERR:55000:runtime_stale','a controller agent is refused');
update atum_private.agent_runtime set runtime='hermes';
update atum_private.cloud_workspace_grants set state='revoked',revoked_at=now() where grant_id=current_setting('t.grant')::uuid;
select is(pg_temp.task('ws_manifest','{}'::jsonb,current_setting('ch.credential2'))->>'reason','grant_revoked','a revoked grant is refused');
update atum_private.cloud_workspace_grants set state='active',revoked_at=null where grant_id=current_setting('t.grant')::uuid;
update atum_private.drive_mappings set state='suspended';
select is(pg_temp.task('ws_manifest','{}'::jsonb,current_setting('ch.credential2'))->>'reason','not_eligible','a suspended Drive is refused');
update atum_private.drive_mappings set state='active';

-- The digest is an attestation, not SQL proof of a different process.
select set_config('t.task',gen_random_uuid()::text,true);
select is(pg_temp.task('ws_manifest','{}'::jsonb,current_setting('ch.credential2'))->>'state','active','the live caller opens its own task');
select is(pg_temp.task('ws_abandon','{}'::jsonb,current_setting('ch.credential2'))->>'reason','conflict','the same digest cannot abandon the live term');
select is(pg_temp.task('ws_abandon',jsonb_build_object('processCredentialId',repeat('c',64)),current_setting('ch.credential2'))->>'state','abandoned',
  'the same bearer can abandon its own live task by attesting a different digest');

-- ── Google ────────────────────────────────────────────────────────────────────────────
-- On the assembled 0475 schema the host must carry synthetic route evidence.
-- Keep this predecessor suite runnable after 0475 rollback as well.
do $$ begin
 if to_regclass('atum_private.google_model_routes') is not null then
  insert into atum_private.google_model_routes values(repeat('a',64),'http://127.0.0.1:18793/v1',array['openai_codex'],true);
  insert into atum_private.agent_runtime_google_fences
   select agent,owner,generation,computer,incarnation,image,repeat('a',64),'http://127.0.0.1:18793/v1',true,true,now()+interval '1 hour'
   from atum_private.agent_runtime where agent=current_setting('ch.agent')::uuid;
  update atum_private.provider_connection_policy set google_data='allowed' where provider='openai_codex';
 end if;
end $$;

create function pg_temp.gp(p_credential text) returns text language sql as $$
  select pg_temp.svc(format('select atum.agent_runtime_google_prepare(%L)::text',p_credential)) $$;
select is(pg_temp.gp(current_setting('ch.credential2')),'ERR:P0001:matrix_denied:not_connected','no connection: nothing to mint');
insert into atum_private.google_connections(owner,revision,state,refresh_ciphertext,key_version,scopes,connected_at)
 values(current_setting('ch.owner')::uuid,1,'ready','v1.'||repeat('a',16)||'.'||repeat('b',22)||'.'||repeat('c',24),1,array[
  'openid','https://www.googleapis.com/auth/userinfo.email','https://www.googleapis.com/auth/gmail.readonly','https://www.googleapis.com/auth/gmail.send',
  'https://www.googleapis.com/auth/calendar.calendarlist.readonly','https://www.googleapis.com/auth/calendar.events','https://www.googleapis.com/auth/drive.readonly',
  'https://www.googleapis.com/auth/gmail.modify','https://www.googleapis.com/auth/calendar','https://www.googleapis.com/auth/drive',
  'https://www.googleapis.com/auth/contacts.readonly','https://www.googleapis.com/auth/spreadsheets','https://www.googleapis.com/auth/documents'],now());
create temporary table gp1 as select pg_temp.gp(current_setting('ch.credential2'))::jsonb r;
select is((select array_agg(k order by k) from gp1,jsonb_object_keys(gp1.r) k),
  array['agentPrincipal','keyVersion','latchedAt','ownerPrincipal','refreshCiphertext','revision','scopes'],'the Shell receives the sealed grant, in the controller path''s shape');
select ok((select r->>'ownerPrincipal'=current_setting('ch.owner') and r->>'agentPrincipal'=current_setting('ch.agent') and (r->>'revision')::int=1 from gp1),
  'the owner and agent are the bearer''s');
select is(pg_temp.svc(format('select atum.agent_runtime_google_confirm(%L,1)::text',current_setting('ch.credential2'))),'true','the mint is confirmed');
select is(pg_temp.svc(format('select atum.agent_runtime_google_confirm(%L,2)::text',current_setting('ch.credential2'))),'false','another revision is not confirmed');
-- The reachable route provider must be allowed (0475); before 0475 this is
-- enforced against the connected provider instead.
select set_config('g.connection',atum.provider_oauth_connect(current_setting('ch.owner')::uuid,'v1.'||repeat('a',16)||'.'||repeat('b',22)||'.'||repeat('c',24),1,now()+interval '1 hour',3600)::text,true);
update atum_private.provider_connection_policy set google_data='unchecked' where provider='openai_codex';
select is(pg_temp.gp(current_setting('ch.credential2')),'ERR:P0001:matrix_denied:not_eligible','an unchecked connected provider refuses the mint');
select is(pg_temp.svc(format('select atum.agent_runtime_google_confirm(%L,1)::text',current_setting('ch.credential2'))),'false','and its confirmation');
update atum_private.provider_connection_policy set google_data='not_allowed' where provider='openai_codex';
select is(pg_temp.gp(current_setting('ch.credential2')),'ERR:P0001:matrix_denied:not_eligible','a not-allowed provider refuses the mint');
update atum_private.provider_connection_policy set google_data='allowed' where provider='openai_codex';
select is(((pg_temp.gp(current_setting('ch.credential2'))::jsonb)->>'revision'),'1','an allowed provider passes');
delete from atum_private.provider_connection_policy where provider='openai_codex';
select is(pg_temp.gp(current_setting('ch.credential2')),'ERR:P0001:matrix_denied:not_eligible','a provider with no policy row is unchecked');
select atum.provider_oauth_disconnect(current_setting('ch.owner')::uuid);
do $$ begin
 if to_regclass('atum_private.google_model_routes') is not null then
  -- A disconnected subscription is unrelated; the attested route still needs policy.
  insert into atum_private.provider_connection_policy values('openai_codex','allowed','allowed','synthetic route test',current_date);
 end if;
end $$;
select is(((pg_temp.gp(current_setting('ch.credential2'))::jsonb)->>'revision'),'1','a disconnected provider holds no Google data');
-- The owner's Google source gate.
insert into atum_private.agent_source_gates(owner,revision,gates,last_request,last_request_hash)
 values(current_setting('ch.owner')::uuid,1,atum_private.agent_source_gate_default()||'{"google":false}',gen_random_uuid(),repeat('e',64));
select is(pg_temp.gp(current_setting('ch.credential2')),'ERR:P0001:matrix_denied:not_eligible','the owner''s Google setting off refuses the mint');
select is(pg_temp.svc(format('select atum.agent_runtime_google_confirm(%L,1)::text',current_setting('ch.credential2'))),'false','and its confirmation');
update atum_private.agent_source_gates set gates=atum_private.agent_source_gate_default() where owner=current_setting('ch.owner')::uuid;
select is(((pg_temp.gp(current_setting('ch.credential2'))::jsonb)->>'revision'),'1','the setting back on passes');
-- Not a Hermes bearer, not Google; a retired or app agent is not eligible.
select is(pg_temp.gp('not-a-credential'),'ERR:P0001:runtime_credential_denied','an unknown bearer cannot mint');
update atum.principals set state='suspended' where id=current_setting('ch.agent')::uuid;
select pg_temp.lk(pg_temp.gp(current_setting('ch.credential2')),'ERR:%','a suspended agent cannot mint');
update atum.principals set state='active' where id=current_setting('ch.agent')::uuid;
-- ── Profiles ──────────────────────────────────────────────────────────────────────────
create function pg_temp.prof(p_input text) returns jsonb language sql as $$
  select pg_temp.svc(format('select atum.agent_runtime_agent_profiles(%L,%L::jsonb)::text',current_setting('ch.credential2'),p_input))::jsonb $$;
select ok((select r->>'executorId'=current_setting('ch.agent') and r->>'originPrincipal'=current_setting('ch.agent') and jsonb_array_length(r->'agents')=1
    and r->'agents'->0->>'principal'=current_setting('ch.agent') from (select pg_temp.prof('{"operation":"list"}') r) x),
  'the roster is the owner''s, with the agent as origin and as its own executor');
select is((select r->'profile'->>'principal' from (select pg_temp.prof('{"operation":"read"}') r) x),current_setting('ch.agent'),'the agent reads its own profile');
select is(pg_temp.prof(format('{"operation":"read","target":"%s"}',gen_random_uuid())),'{"error":"missing"}'::jsonb,'an unknown target is missing');
select is(pg_temp.prof('{"operation":"update"}'),'{"error":"invalid"}'::jsonb,'an incomplete update is invalid');
select is(pg_temp.svc(format('select atum.agent_runtime_agent_profiles(%L,%L::jsonb)::text','not-a-credential','{"operation":"list"}')),'ERR:P0001:runtime_credential_denied','no bearer, no roster');

-- ── UNVERIFIED #2: DA `devices list` answers for a Hermes agent's old executor row ───
select ok((select runtime='hermes' from atum_private.agent_runtime where agent=current_setting('ch.agent')::uuid),'the agent runs on the Hermes path');
insert into atum_private.cloud_controller_credentials(controller,digest) values('46500000-0000-4000-8000-000000000010',repeat('d',64));
select is(jsonb_typeof(pg_temp.svc(format('select atum.cloud_controller_devices(%L,%L,%L,%L::jsonb)::text','46500000-0000-4000-8000-000000000010',
  repeat('d',64),'46500000-0000-4000-8000-000000000011','{"executorId":"46500000-0000-4000-8000-000000000011","operation":"list"}'))::jsonb->'deviceServices'),'array',
  'the controller''s devices list answers for the Hermes agent''s executor row');

-- Exercise a real legacy enrollment/session, retained after the move.
update atum_private.cloud_controllers set active=false where id='46500000-0000-4000-8000-000000000010';
select set_config('f.personal_space','storage$legacy',true);
\ir ../../scripts/cloud-file-test-fixture.sql
create function pg_temp.legacy(p_name text,p_body jsonb default null) returns text language sql as $$
 select pg_temp.svc(case when p_name in ('cloud_controller_definition','cloud_controller_definition_soul','cloud_controller_agent_profiles') then
   format('select atum.%I(%L::uuid,%L::uuid,%L%s)::text',p_name,'16100000-0000-4000-8000-000000000001',
     current_setting('f.executor'),repeat('c',64),case
       when p_name='cloud_controller_definition_soul' then ',0,''legacy soul'''
       when p_body is null then '' else format(',%L::jsonb',p_body) end)
 else format('select atum.%I(%L::uuid,%L,%L::uuid,%L::jsonb)::text',p_name,
   '16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor'),
   p_body||jsonb_build_object('executorId',current_setting('f.executor'))) end) $$;
create temporary table legacy_calls(name text,body jsonb);
insert into legacy_calls values
 ('cloud_controller_agent_profiles','{"operation":"list"}'),
 ('cloud_controller_agent_profiles','{"operation":"read"}'),
 ('cloud_controller_agent_profiles','{"operation":"update","expectedDefinitionRevision":0,"expectedIdentityRevision":1,"soul":"legacy soul"}'),
 ('cloud_controller_definition',null),('cloud_controller_definition_soul',null),
 ('cloud_controller_room_cursors','{"operation":"read"}'),
 ('cloud_controller_room_cursors','{"operation":"write","cursors":[]}'),
 ('cloud_controller_access','{"profile":"atum.agent-access/1","operation":"tick"}'),
 ('cloud_controller_daily_cap_notice','{"profile":"atum.daily-cap-notice/1","operation":"claim","claimToken":"47300000-0000-4000-8000-000000000099"}');
select ok(pg_temp.legacy(name,body) not like 'ERR:%','absent runtime retains '||name||coalesce(body->>'operation','')) from legacy_calls;
insert into atum_private.agent_runtime(agent,owner,runtime) values(current_setting('f.agent')::uuid,current_setting('f.owner')::uuid,'controller');
select ok(pg_temp.legacy(name,body) not like 'ERR:%','controller runtime retains '||name||coalesce(body->>'operation','')) from legacy_calls;
update atum_private.agent_runtime set runtime='hermes',computer='46500000-0000-4000-8000-000000000003' where agent=current_setting('f.agent')::uuid;
select pg_temp.lk(pg_temp.legacy(name,body),'ERR:P0001:matrix_denied%','Hermes refuses '||name||coalesce(body->>'operation','')) from legacy_calls;

select * from finish();
rollback;
