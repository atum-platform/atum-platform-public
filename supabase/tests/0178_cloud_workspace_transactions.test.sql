begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(98);
\ir ../../scripts/cloud-file-test-fixture.sql
-- A named fixture makes the workspace label invariant independent of the default name.
update atum.assistants set display_name='Cedar' where principal=current_setting('f.agent')::uuid;

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text; v_detail text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text,v_detail=pg_exception_detail;
  return v_state||':'||v_msg||coalesce(':'||nullif(v_detail,''),'');
end $$;
create function pg_temp.lease() returns text language sql as $$ select r->>'leaseToken' from fl $$;
-- The files resource exactly as the route calls it (a task-file body carries no executorId).
create function pg_temp.files(p_input jsonb,p_digest text default repeat('c',64)) returns jsonb language sql as $$
  select atum.cloud_controller_file_operation('16100000-0000-4000-8000-000000000001',p_digest,current_setting('f.executor')::uuid,p_input) $$;
create function pg_temp.ws(p_input jsonb) returns jsonb language sql as $$
  select pg_temp.files(jsonb_build_object('executorId',current_setting('f.executor'))||p_input) $$;
create function pg_temp.ws_err(p_input jsonb) returns text language sql as $$ select pg_temp.err(format('select pg_temp.ws(%L)',p_input)) $$;
-- One task-bound operation: the current lease token, the grant and the task, plus its fields.
create function pg_temp.req(p_op text,p_task text,p_extra jsonb default '{}') returns jsonb language sql as $$
  select jsonb_build_object('operation',p_op,'leaseToken',pg_temp.lease(),'grantId',current_setting('t.grant'),'taskId',p_task)||p_extra $$;
create function pg_temp.op(p_op text,p_task text,p_extra jsonb default '{}') returns jsonb language sql as $$
  select pg_temp.ws(pg_temp.req(p_op,p_task,p_extra)) $$;
create function pg_temp.why(p_op text,p_task text,p_extra jsonb default '{}') returns text language sql as $$
  select coalesce(r->>'reason',r->>'state') from (select pg_temp.op(p_op,p_task,p_extra) r) x $$;
create function pg_temp.op_err(p_op text,p_task text,p_extra jsonb default '{}') returns text language sql as $$
  select pg_temp.ws_err(pg_temp.req(p_op,p_task,p_extra)) $$;
create function pg_temp.res(p_opaque text,p_space text default 'personal') returns jsonb language sql as $$
  select jsonb_build_object('storage','storage','space',p_space,'opaque',p_opaque) $$;
create function pg_temp.stage(p_task text,p_artifact text,p_sha text,p_size bigint) returns jsonb language sql as $$
  select jsonb_build_object('artifactId',p_artifact,'sha256',p_sha,'size',p_size) $$;
create function pg_temp.placement(p_path text,p_artifact text,p_sha text,p_mode text default 'create',p_base text default null) returns jsonb language sql as $$
  select jsonb_build_object('path',p_path,'mode',p_mode,'baseEtag',p_base,'artifactId',p_artifact,'sha256',p_sha) $$;
create function pg_temp.commit(p_placements jsonb,p_dependencies jsonb default null) returns jsonb language sql as $$
  select jsonb_build_object('inputManifestHash',repeat('9c',32),'dependencies',coalesce(p_dependencies,
    jsonb_build_array(jsonb_build_object('resource',pg_temp.res('ws-node'),'path','notes/a.md','etag','"etag-a-1"'))),'placements',p_placements) $$;
create function pg_temp.result(p_result text,p_state text) returns jsonb language sql as $$
  select jsonb_build_object('result',p_result,'dependencyCheck',jsonb_build_object('at',1791100830000,'changed','[]'::jsonb),
    'outputs',jsonb_build_array(jsonb_build_object('path','brief.md','state',p_state,
      'placed',case when p_state='placed' then jsonb_build_object('resource',pg_temp.res('brief-node'),'etag','"etag-brief-1"') else null end,
      'siblingPath',null))) $$;
create function pg_temp.summary(p_sha text,p_result text,p_state text) returns jsonb language sql as $$
  select jsonb_build_object('step','record','recordSha256',p_sha,'summary',jsonb_build_object('result',p_result,'inputManifestHash',repeat('9c',32),
    'outputs',jsonb_build_array(jsonb_build_object('path','brief.md','state',p_state)))) $$;

-- ── Privileges and the blast radius ───────────────────────────────────────────────────
select ok(has_function_privilege('service_role','atum.cloud_controller_file_operation(uuid,text,uuid,jsonb)','EXECUTE')
  and has_function_privilege('service_role','atum.cloud_workspace_grant_request(uuid,jsonb)','EXECUTE')
  and not has_function_privilege('anon','atum.cloud_workspace_grant_request(uuid,jsonb)','EXECUTE')
  and not has_function_privilege('authenticated','atum.cloud_controller_file_operation(uuid,text,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('atum_drive_ingress','atum.cloud_controller_file_operation(uuid,text,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('service_role','atum_private.cloud_workspace_operation(uuid,text,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('service_role','atum_private.cloud_task_file_operation(uuid,text,uuid,jsonb)','EXECUTE')
  and not has_table_privilege('service_role','atum_private.cloud_workspace_grants','SELECT')
  and not has_table_privilege('service_role','atum_private.cloud_workspace_tasks','SELECT')
  and not has_table_privilege('service_role','atum_private.cloud_workspace_artifacts','SELECT'),
  'workspace authority is a controller and owner capability; its tables and inner functions stay private');
-- md5 of prosrc (the text between the dollar quotes) is version-independent: 0161's body moved, unchanged.
select is((select md5(prosrc) from pg_proc where oid='atum_private.cloud_task_file_operation(uuid,text,uuid,jsonb)'::regprocedure),
  '2c40586ae40efb581ad4bf7ca5d84da0','task files keep 0161''s exact body behind the dispatcher');
select ok((select prosecdef and proconfig='{"search_path=pg_catalog, pg_temp"}' from pg_proc
  where oid='atum_private.cloud_task_file_operation(uuid,text,uuid,jsonb)'::regprocedure),'the moved body keeps its definer and search path');
select is(pg_temp.files(jsonb_build_object('operation','read','grantId',gen_random_uuid(),'invocationId',current_setting('f.invocation'))),
  '{"state":"revoked"}'::jsonb,'a task-file read still reaches 0161''s body');
select is(pg_temp.err(format('select pg_temp.files(%L)',jsonb_build_object('operation','list','invocationId',current_setting('f.invocation')))),
  'P0001:matrix_invalid','an operation outside 0161''s set is still refused there');
select is(pg_temp.ws_err('{"operation":"ws_unknown"}'),'P0001:matrix_invalid:invalid','an unknown ws_ operation is invalid');

-- ── Folder names and the exclusion list ───────────────────────────────────────────────
select is(atum_private.cloud_workspace_folder('Trợ lý','00352723-50a2-4116-8708-cf37c57a453e'),'Tro ly','a Vietnamese name folds to ASCII');
select is(atum_private.cloud_workspace_folder('Đức/x:y','00352723-50a2-4116-8708-cf37c57a453e'),'Duc-x-y','path characters never split a folder');
select is(atum_private.cloud_workspace_folder('. hidden','00352723-50a2-4116-8708-cf37c57a453e'),'hidden','no hidden folder');
select is(atum_private.cloud_workspace_folder('日本','00352723-50a2-4116-8708-cf37c57a453e'),'Agent 00352723','a name with no ASCII falls back to the agent');
create temporary table excluded_paths(p text) on commit drop;
insert into excluded_paths values ('.hermes/plugins/x.py'),('notes/.env'),('.env.local'),('.envrc'),('a/b/state.db'),('state.db-wal'),
  ('cache.sqlite3'),('x-journal'),('id_ed25519'),('id_rsa.pub'),('keys/k.pem'),('.git/config'),('node_modules/x/index.js'),('Venv/bin/python'),
  ('.DS_Store'),('._brief.md'),('~$doc.docx'),('.~lock.x#'),('doc.md~'),('.x.swp'),('.atum-drive-journal.db'),('.sync_abc.db'),
  ('.atum/tasks/x.json'),('A/.SSH/config');
select is((select count(*)::int from excluded_paths where not atum_private.cloud_workspace_excluded(p)),0,
  'secrets, databases, engine journals, caches and the transaction area are excluded');
select is((select count(*)::int from unnest(array['notes/a.md','brief.md','Cargo.lock','package-lock.json','.github/workflows/ci.yml','NOTES',
    'reports/2026/brief (T 2026-10-04 9d0e1f2a).md','db.md','environment.txt','venv.md']) p where atum_private.cloud_workspace_excluded(p)),0,
  'ordinary project files are not excluded');

-- ── The owner's grant: create-or-get, pending until the broker makes the folder ───────
select is(pg_temp.err(format('select atum.cloud_workspace_grant_request(%L,%L)',current_setting('f.owner'),'{"agentPrincipal":"x"}')),
  'P0001:matrix_invalid:invalid','a malformed grant request is invalid');
select is(pg_temp.err(format('select atum.cloud_workspace_grant_request(%L,%L)',current_setting('f.owner'),
  jsonb_build_object('agentPrincipal',current_setting('f.agent'),'ownerPrincipal',current_setting('f.owner')))),
  'P0001:matrix_invalid:invalid','a grant request naming an owner is invalid');
select is(pg_temp.err(format('select atum.cloud_workspace_grant_request(%L,%L)',current_setting('f.owner'),jsonb_build_object('agentPrincipal',gen_random_uuid()))),
  'P0001:matrix_denied:not_eligible','only the owner''s own active agent has a workspace');
create temporary table g1 as select atum.cloud_workspace_grant_request(current_setting('f.owner')::uuid,jsonb_build_object('agentPrincipal',current_setting('f.agent'))) r;
select set_config('t.grant',(select r->>'grantId' from g1),true);
select is((select r->>'label' from g1),'/Agents/Cedar','the folder is named after the agent');
select is((select array_agg(k order by k) from g1,jsonb_object_keys(g1.r) k),array['agentPrincipal','createdAt','grantId','label'],
  'the grant response is exactly the contract''s shape');
select is(atum.cloud_workspace_grant_request(current_setting('f.owner')::uuid,jsonb_build_object('agentPrincipal',current_setting('f.agent'))),
  (select r from g1),'asking again returns the same live grant');
select is((select state from atum_private.cloud_workspace_grants where grant_id=current_setting('t.grant')::uuid),'pending','a new grant waits for its folder');
select is(pg_temp.ws('{"operation":"ws_grant"}')-'createdAt',
  jsonb_build_object('state','pending','grantId',current_setting('t.grant'),'agentPrincipal',current_setting('f.agent'),'label','/Agents/Cedar'),
  'the controller finds the pending grant without a lease');
select is(pg_temp.err(format('select pg_temp.files(%L,%L)',jsonb_build_object('executorId',current_setting('f.executor'),'operation','ws_grant'),repeat('d',64))),
  'P0001:matrix_denied','a stale controller credential is refused');
select is(pg_temp.ws_err(jsonb_build_object('operation','ws_grant','executorId',gen_random_uuid())),'P0001:matrix_invalid:invalid',
  'the body names the executor of the route');

-- ── ws_manifest opens the task under the current lease term ───────────────────────────
select set_config('t.task1',gen_random_uuid()::text,true);
select is(pg_temp.why('ws_manifest',current_setting('t.task1'),jsonb_build_object('leaseToken',gen_random_uuid())),'stale_term',
  'another lease token is a stale term');
select is(pg_temp.why('ws_manifest',current_setting('t.task1'),jsonb_build_object('grantId',gen_random_uuid())),'not_found','an unknown grant is not found');
select is(pg_temp.op_err('ws_manifest',current_setting('t.task1'),jsonb_build_object('agentPrincipal',current_setting('f.agent'))),
  'P0001:matrix_invalid:invalid','a request naming its agent is invalid');
create temporary table m1 as select pg_temp.op('ws_manifest',current_setting('t.task1')) r;
select is((select r->>'state' from m1),'active','the manifest is authorized');
select is((select (r->'authorization')-'taskId'-'grantId'-'principal'-'agent' from m1),jsonb_build_object('userId','DriveUser-161',
  'username','01JDRVCMPNXQ7R8S9T0V2W3X4Y','personalSpaceId','storage$personal','workspace',jsonb_build_object('resource',null,'label','/Agents/Cedar'),
  'leaseGeneration',1,'invocationId',null),'the broker learns the owner''s Drive identity, the folder and the term');
select ok((select r->'authorization'->>'principal'=current_setting('f.owner') and r->'authorization'->>'agent'=current_setting('f.agent')
  and r->'authorization'->>'taskId'=current_setting('t.task1') and r->'authorization'->>'grantId'=current_setting('t.grant') from m1),
  'the authorization names the owner, the agent, the grant and the task');
select is(pg_temp.why('ws_manifest',current_setting('t.task1')),'active','an open task may be listed again');
select is(pg_temp.why('ws_manifest',current_setting('f.invocation')),'active','a task may be the turn''s invocation');
select is((select invocation_id::text from atum_private.cloud_workspace_tasks where task_id=current_setting('f.invocation')::uuid),current_setting('f.invocation'),
  'the index links a task to its invocation');

-- ── ws_place activate: the broker made the folder ─────────────────────────────────────
select is(pg_temp.op_err('ws_place',current_setting('t.task1'),'{"step":"activate"}'),'P0001:matrix_invalid:invalid','activation names the folder''s resource');
select is(pg_temp.why('ws_place',current_setting('t.task1'),jsonb_build_object('step','activate','resource',pg_temp.res('x','someone-else'))),'invalid',
  'a folder outside the owner''s space is refused');
create temporary table a1 as select pg_temp.op('ws_place',current_setting('t.task1'),jsonb_build_object('step','activate','resource',pg_temp.res('ws-node'))) r;
select is((select r->'authorization'->'workspace' from a1),jsonb_build_object('resource',pg_temp.res('ws-node'),'label','/Agents/Cedar'),
  'activation answers with the folder');
select is((select state from atum_private.cloud_workspace_grants where grant_id=current_setting('t.grant')::uuid),'active','the grant is active');
select is(pg_temp.ws('{"operation":"ws_grant"}')->'resource',pg_temp.res('ws-node'),'the controller now learns the folder');
select is(pg_temp.why('ws_place',current_setting('t.task1'),jsonb_build_object('step','activate','resource',pg_temp.res('other'))),'conflict',
  'an active folder is replaced only from the folder it replaces');

-- ── ws_read and ws_stage ──────────────────────────────────────────────────────────────
select is(pg_temp.op('ws_read',current_setting('t.task1'),jsonb_build_object('resource',pg_temp.res('file-a'),'etag','"etag-a-1"'))->'read',
  jsonb_build_object('resource',pg_temp.res('file-a'),'etag','"etag-a-1"'),'a read is pinned to its resource and ETag');
select is(pg_temp.why('ws_read',current_setting('t.task1'),jsonb_build_object('resource',pg_temp.res('x','elsewhere'),'etag','"e"')),'not_found',
  'a read outside the owner''s space is refused');
select set_config('t.art1','0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d',true);
select is(pg_temp.op('ws_stage',current_setting('t.task1'),pg_temp.stage(current_setting('t.task1'),current_setting('t.art1'),repeat('2a',32),2048))->'artifact',
  jsonb_build_object('sha256',repeat('2a',32),'size',2048),'an artifact is staged');
select is((select state from atum_private.cloud_workspace_tasks where task_id=current_setting('t.task1')::uuid),'staged','the task is staged');
select is(pg_temp.why('ws_stage',current_setting('t.task1'),pg_temp.stage(current_setting('t.task1'),current_setting('t.art1'),repeat('2a',32),2048)),'active',
  'staging the same artifact again is the same artifact');
select is(pg_temp.why('ws_stage',current_setting('t.task1'),pg_temp.stage(current_setting('t.task1'),current_setting('t.art1'),repeat('2b',32),2048)),'conflict',
  'an artifact ID never names other bytes');
select is(pg_temp.op_err('ws_stage',current_setting('t.task1'),pg_temp.stage(current_setting('t.task1'),gen_random_uuid()::text,repeat('2b',32),33554433)),
  'P0001:matrix_invalid:invalid','an artifact is at most 32 MiB');
select is(pg_temp.why('ws_stage',current_setting('t.task1'),pg_temp.stage(current_setting('t.task1'),gen_random_uuid()::text,repeat('2c',32),33554432)),'active',
  'one artifact of 32 MiB fits');
select is(pg_temp.why('ws_stage',current_setting('t.task1'),pg_temp.stage(current_setting('t.task1'),gen_random_uuid()::text,repeat('2d',32),33554432)),'too_large',
  'a task stages at most 64 MiB');
select is((select array_agg(s order by n) from (select n,pg_temp.why('ws_stage',current_setting('t.task1'),
    pg_temp.stage(current_setting('t.task1'),gen_random_uuid()::text,repeat('3a',32),1)) s from generate_series(1,15) n) x),
  array_fill('active'::text,array[14])||'too_many'::text,'a task stages at most 16 artifacts');

-- ── ws_commit admits the one commit ───────────────────────────────────────────────────
select is(pg_temp.why('ws_commit',current_setting('t.task1'),pg_temp.commit(jsonb_build_array(pg_temp.placement('.hermes/plugins/x.py',current_setting('t.art1'),
  repeat('2a',32))))),'excluded_name','a write to an excluded name is refused');
select is(pg_temp.why('ws_commit',current_setting('t.task1'),pg_temp.commit(jsonb_build_array(pg_temp.placement('brief.md',current_setting('t.art1'),
  repeat('2f',32))))),'not_found','a placement names a staged artifact byte for byte');
select is(pg_temp.why('ws_commit',current_setting('t.task1'),pg_temp.commit(jsonb_build_array(pg_temp.placement('brief.md',current_setting('t.art1'),repeat('2a',32))),
  jsonb_build_array(jsonb_build_object('resource',pg_temp.res('elsewhere'),'path','notes/a.md','etag','"e"')))),'invalid',
  'every dependency is inside the task''s folder');
select is(pg_temp.op_err('ws_commit',current_setting('t.task1'),pg_temp.commit(jsonb_build_array(pg_temp.placement('../escape.md',current_setting('t.art1'),
  repeat('2a',32))))),'P0001:matrix_invalid:invalid','no path leaves the folder');
select is(pg_temp.op_err('ws_commit',current_setting('t.task1'),pg_temp.commit(jsonb_build_array(pg_temp.placement('brief.md',current_setting('t.art1'),
  repeat('2a',32),'create','"x"')))),'P0001:matrix_invalid:invalid','a create has no base ETag');
select is(pg_temp.why('ws_commit',current_setting('t.task1'),pg_temp.commit(jsonb_build_array(pg_temp.placement('brief.md',current_setting('t.art1'),repeat('2a',32)),
  pg_temp.placement('BRIEF.md',gen_random_uuid()::text,repeat('2a',32))))),'invalid','two placements never name one file (case-insensitive)');
create temporary table c1 as select pg_temp.op('ws_commit',current_setting('t.task1'),
  pg_temp.commit(jsonb_build_array(pg_temp.placement('brief.md',current_setting('t.art1'),repeat('2a',32))))) r;
select is((select r->>'state' from c1),'active','the commit is admitted');
select is((select r->'artifacts' from c1),jsonb_build_array(jsonb_build_object('artifactId',current_setting('t.art1'),'sha256',repeat('2a',32),'size',2048)),
  'the broker learns the staged artifacts it places');
select set_config('t.adm1',(select r->>'admissionId' from c1),true);
select is((select state from atum_private.cloud_workspace_tasks where task_id=current_setting('t.task1')::uuid),'checking','the task is checking');
select is(pg_temp.why('ws_abandon',current_setting('t.task1')),'conflict','an admitted checking task cannot be abandoned');
select is(pg_temp.why('ws_commit',current_setting('t.task1'),pg_temp.commit('[]'::jsonb)),'conflict','a second commit is never admitted');
select is(pg_temp.why('ws_stage',current_setting('t.task1'),pg_temp.stage(current_setting('t.task1'),gen_random_uuid()::text,repeat('4a',32),1)),'conflict',
  'nothing is staged into a checking task');

-- ── ws_place guard, finish and record ─────────────────────────────────────────────────
select is(pg_temp.why('ws_place',current_setting('t.task1'),jsonb_build_object('step','guard','admissionId',gen_random_uuid())),'conflict','a guard names the admission');
select is(pg_temp.why('ws_place',current_setting('t.task1'),jsonb_build_object('step','guard','admissionId',current_setting('t.adm1'))),'active',
  'the guard holds while the term holds');
select is(pg_temp.op_err('ws_place',current_setting('t.task1'),jsonb_build_object('step','finish','admissionId',current_setting('t.adm1'),
  'result',pg_temp.result('committed','placed')||jsonb_build_object('outputs','[]'::jsonb))),'P0001:matrix_invalid:invalid',
  'a finish reports exactly the admitted placements');
select is(pg_temp.why('ws_place',current_setting('t.task1'),jsonb_build_object('step','finish','admissionId',current_setting('t.adm1'),
  'result',pg_temp.result('committed','placed'))),'recorded','the outcome is recorded');
select is((select state from atum_private.cloud_workspace_tasks where task_id=current_setting('t.task1')::uuid),'committed','the task is committed');
select is(pg_temp.why('ws_place',current_setting('t.task1'),jsonb_build_object('step','finish','admissionId',current_setting('t.adm1'),
  'result',pg_temp.result('committed','placed'))),'recorded','the same finish again is the same record');
select is(pg_temp.why('ws_place',current_setting('t.task1'),jsonb_build_object('step','finish','admissionId',current_setting('t.adm1'),
  'result',pg_temp.result('unknown','unknown'))),'conflict','a recorded outcome is never rewritten');
select is(pg_temp.op('ws_commit',current_setting('t.task1'),pg_temp.commit(jsonb_build_array(pg_temp.placement('brief.md',current_setting('t.art1'),repeat('2a',32))))),
  jsonb_build_object('state','terminal','result',pg_temp.result('committed','placed')),'the identical commit learns what it did and runs nothing');
select is(pg_temp.why('ws_commit',current_setting('t.task1'),pg_temp.commit('[]'::jsonb)),'conflict','another commit of a finished task is refused');
select is(pg_temp.why('ws_place',current_setting('t.task1'),pg_temp.summary(repeat('5a',32),'committed','sibling')),'conflict',
  'a transaction manifest must state the recorded outcome');
select is(pg_temp.why('ws_place',current_setting('t.task1'),pg_temp.summary(repeat('5a',32),'committed','placed')),'active','a faithful transaction manifest may be written');
select is(pg_temp.why('ws_place',current_setting('t.task1'),pg_temp.summary(repeat('5a',32),'committed','placed')),'active','the same record again is idempotent');
select is(pg_temp.why('ws_place',current_setting('t.task1'),pg_temp.summary(repeat('5b',32),'committed','placed')),'conflict','the record is written once');

-- Old tasks can be abandoned by the new writer, never by the old writer or after admission.
select set_config('t.recover_open',gen_random_uuid()::text,true);
select set_config('t.recover_staged',gen_random_uuid()::text,true);
select pg_temp.op('ws_manifest',current_setting('t.recover_open'));
select pg_temp.op('ws_manifest',current_setting('t.recover_staged'));
select pg_temp.op('ws_stage',current_setting('t.recover_staged'),pg_temp.stage(current_setting('t.recover_staged'),'17800000-0000-4000-8000-0000000000ba',repeat('ba',32),10));
select is(pg_temp.why('ws_abandon',current_setting('t.recover_open')),'conflict','the current writer cannot abandon its live open task');
select set_config('t.next_lease',gen_random_uuid()::text,true);
update atum_private.matrix_executor_leases set token=current_setting('t.next_lease')::uuid where agent=current_setting('f.agent')::uuid;
select is(pg_temp.why('ws_abandon',current_setting('t.recover_open')),'stale_term','the old token cannot abandon after takeover');
select is(pg_temp.why('ws_manifest',current_setting('t.recover_open'),jsonb_build_object('leaseToken',current_setting('t.next_lease'))),'stale_term',
  'the stuck old task is still fenced from reopening');
select is(pg_temp.why('ws_abandon',current_setting('t.recover_open'),jsonb_build_object('leaseToken',current_setting('t.next_lease'))),'abandoned','the new writer abandons an old open task');
select is(pg_temp.why('ws_abandon',current_setting('t.recover_staged'),jsonb_build_object('leaseToken',current_setting('t.next_lease'))),'abandoned','the new writer abandons an old staged task');
select is(pg_temp.why('ws_abandon',current_setting('t.recover_open'),jsonb_build_object('leaseToken',current_setting('t.next_lease'))),'abandoned','abandon is idempotent');
select is(pg_temp.why('ws_abandon',current_setting('t.task1'),jsonb_build_object('leaseToken',current_setting('t.next_lease'))),'conflict','a terminal commit cannot be abandoned');
select is(pg_temp.why('ws_abandon',gen_random_uuid()::text,jsonb_build_object('leaseToken',current_setting('t.next_lease'))),'not_found','an unknown task is not created by abandon');
select is(pg_temp.why('ws_abandon',current_setting('t.recover_staged'),jsonb_build_object('leaseToken',current_setting('t.next_lease'),'grantId',gen_random_uuid())),'not_found','a foreign grant cannot abandon a task');
select is(pg_temp.why('ws_stage',current_setting('t.recover_staged'),pg_temp.stage(current_setting('t.recover_staged'),'17800000-0000-4000-8000-0000000000bb',repeat('bb',32),10)
  ||jsonb_build_object('leaseToken',current_setting('t.next_lease'))),'stale_term','an abandoned task cannot stage under the new term');
select ok((select bool_and(finished_at is not null and result is null and commit_admission is null) from atum_private.cloud_workspace_tasks
  where task_id in (current_setting('t.recover_open')::uuid,current_setting('t.recover_staged')::uuid)),'abandon leaves no placement admission or invented commit result');
-- Restore the original term for the remaining independent finish-boundary assertions.
update atum_private.matrix_executor_leases set token=pg_temp.lease()::uuid where agent=current_setting('f.agent')::uuid;

-- ── A lost lease ends every step but the finish ───────────────────────────────────────
select set_config('t.task2',gen_random_uuid()::text,true);
select set_config('t.art2',gen_random_uuid()::text,true);
select pg_temp.op('ws_manifest',current_setting('t.task2'));
select pg_temp.op('ws_stage',current_setting('t.task2'),pg_temp.stage(current_setting('t.task2'),current_setting('t.art2'),repeat('6a',32),3));
select set_config('t.adm2',pg_temp.op('ws_commit',current_setting('t.task2'),pg_temp.commit(jsonb_build_array(
  pg_temp.placement('brief.md',current_setting('t.art2'),repeat('6a',32)))))->>'admissionId',true);
select ok(current_setting('t.adm2') ~ '^[0-9a-f-]{36}$','a second task is admitted');
update atum_private.matrix_executor_leases set expires_at=clock_timestamp()-interval '1 second' where agent=current_setting('f.agent')::uuid;
select is(pg_temp.why('ws_place',current_setting('t.task2'),jsonb_build_object('step','guard','admissionId',current_setting('t.adm2'))),'stale_term',
  'no write is guarded after the term');
select is(pg_temp.why('ws_manifest',gen_random_uuid()::text),'stale_term','no task opens after the term');
select is(pg_temp.why('ws_place',current_setting('t.task2'),jsonb_build_object('step','finish','admissionId',current_setting('t.adm2'),
  'result',pg_temp.result('unknown','unknown'))),'recorded','what happened is recorded after the term ended');
select is((select state from atum_private.cloud_workspace_tasks where task_id=current_setting('t.task2')::uuid),'unknown','the task is unknown, terminally');
update atum_private.matrix_executor_leases set expires_at=clock_timestamp()+interval '10 minutes' where agent=current_setting('f.agent')::uuid;
select is(pg_temp.why('ws_abandon',current_setting('t.task2')),'conflict','unknown placement effects remain terminal and cannot be abandoned');
select is(pg_temp.why('ws_place',current_setting('t.task2'),jsonb_build_object('step','finish','admissionId',current_setting('t.adm2'),
  'result',pg_temp.result('unknown','unknown'),'leaseToken',gen_random_uuid())),'stale_term','only the admitting term''s token records its finish');

-- ── Not eligible, revoked, someone else's ─────────────────────────────────────────────
update atum_private.drive_mappings set state='suspended' where principal=current_setting('f.owner')::uuid;
select is(pg_temp.why('ws_manifest',gen_random_uuid()::text),'not_eligible','a suspended Drive is not eligible');
update atum_private.drive_mappings set state='active' where principal=current_setting('f.owner')::uuid;
select set_config('t.other',(select atum.matrix_resolve_principal('https://authority.test/','01JDRVCMPNXQ7R8S9T0V2W3X5Z')->>'principal'),true);
insert into atum_private.cloud_workspace_grants(grant_id,owner_principal,agent_principal,label,state)
  values('17800000-0000-4000-8000-0000000000aa',current_setting('t.other')::uuid,current_setting('f.agent')::uuid,'/Agents/Other','pending');
select is(pg_temp.why('ws_manifest',gen_random_uuid()::text,'{"grantId":"17800000-0000-4000-8000-0000000000aa"}'),'not_found','another owner''s grant is not found');
select is(atum.cloud_workspace_grant_revoke(current_setting('f.owner')::uuid,jsonb_build_object('grantId',current_setting('t.grant')))->>'state','revoked',
  'the owner revokes the workspace');
select is(pg_temp.why('ws_manifest',gen_random_uuid()::text),'grant_revoked','a revoked grant is refused');
select is(pg_temp.ws('{"operation":"ws_grant"}'),'{"state":"none"}'::jsonb,'the controller finds no live grant');
select isnt(atum.cloud_workspace_grant_request(current_setting('f.owner')::uuid,jsonb_build_object('agentPrincipal',current_setting('f.agent')))->>'grantId',
  current_setting('t.grant'),'a new grant may follow a revoked one');
select is(pg_temp.err(format('select atum.cloud_workspace_grant_revoke(%L,%L)',current_setting('f.owner'),jsonb_build_object('grantId',gen_random_uuid()))),
  'P0001:matrix_not_found','an unknown grant cannot be revoked');
select is((select count(*)::int from atum_private.cloud_workspace_grants where owner_principal=current_setting('f.owner')::uuid and state in ('pending','active')),1,
  'one live grant per agent');

select * from finish();
rollback;
