begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql
create function pg_temp.file_list(extra jsonb default '{}'::jsonb) returns jsonb language sql as $$
select atum.cloud_controller_file_list('16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
  jsonb_build_object('operation','list','invocationId',current_setting('f.invocation'))||extra)
$$;
select is(jsonb_array_length(pg_temp.file_list()->'grants'),0,'no owner grant means no resource discovery');
create temporary table selected_request as select jsonb_build_object(
 'requestId','16100000-0000-4000-8000-000000000010','agentPrincipal',current_setting('f.agent'),'roomId','!files:test','eventId','$files',
 'mode','create','resource','{"storage":"storage","space":"personal","opaque":"parent"}'::jsonb,'size',100,'leafName','output.txt') input;
create temporary table grant_selected as select atum.cloud_file_grant_issue(current_setting('f.owner')::uuid,input) r from selected_request;
select is(atum.cloud_file_grant_issue(current_setting('f.owner')::uuid,(select input from selected_request))->>'grantId',
 (select r->>'grantId' from grant_selected),'exact owner request replay retains the selected grant');
create temporary table grant_other_event as select atum.cloud_file_grant_issue(current_setting('f.owner')::uuid,jsonb_build_object(
 'requestId','16100000-0000-4000-8000-000000000011','agentPrincipal',current_setting('f.agent'),'roomId','!files:test','eventId','$other',
 'mode','create','resource','{"storage":"storage","space":"personal","opaque":"parent"}'::jsonb,'size',100,'leafName','other.txt')) r;
select is(pg_temp.file_list()->'grants'->0->>'grantId',(select r->>'grantId' from grant_selected),'projection names only the owner-selected grant');
select is(pg_temp.file_list()->'grants'->0->>'requestId',(select input->>'requestId' from selected_request),'projection preserves the owner request id');
select is(pg_temp.file_list()->'grants'->0->>'label','output.txt','display label comes from the selected leaf');
select is(jsonb_array_length(pg_temp.file_list()->'grants'),1,'another event grant is not selected for this invocation');
select ok(not exists(select 1 from jsonb_array_elements(pg_temp.file_list()->'grants') g where g->>'grantId'=(select r->>'grantId' from grant_other_event)),
 'another event grant is never projected');
select ok(not (pg_temp.file_list()->'grants'->0)?'resource','projection exposes no storage authority or secret');
select is(pg_temp.file_list(jsonb_build_object('invocationId',gen_random_uuid()))->>'state','revoked','foreign turn cannot list grants');
select throws_ok($$select pg_temp.file_list('{"grantId":"extra"}')$$,'P0001','matrix_invalid','list has a closed request shape');
select ok(not has_function_privilege('authenticated','atum.cloud_controller_file_list(uuid,text,uuid,jsonb)','EXECUTE')
 and not has_function_privilege('atum_drive_ingress','atum.cloud_controller_file_list(uuid,text,uuid,jsonb)','EXECUTE'),'projection is service-only');
select atum.cloud_stop_turn(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'!files:test','$files');
select is(pg_temp.file_list()->>'state','revoked','stop withdraws grant discovery');
select * from finish();
rollback;
