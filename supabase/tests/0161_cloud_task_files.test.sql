begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql

create function pg_temp.issue(mode text, opaque text, request_id uuid default gen_random_uuid()) returns jsonb language sql as $$
 select atum.cloud_file_grant_issue(current_setting('f.owner')::uuid,jsonb_build_object('requestId',request_id,'agentPrincipal',current_setting('f.agent'),
  'roomId','!files:test','eventId','$files','mode',mode,'resource',jsonb_build_object('storage','storage','space','personal','opaque',opaque),'size',100)
  ||case when mode='create' then '{"leafName":"output.txt"}'::jsonb else '{"etag":"original-version"}'::jsonb end)
$$;
create function pg_temp.files(input jsonb) returns jsonb language sql as $$
 select atum.cloud_controller_file_operation('16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
  jsonb_build_object('invocationId',current_setting('f.invocation'))||input)
$$;
select ok(not has_table_privilege('service_role','atum_private.cloud_file_grants','SELECT,INSERT,UPDATE,DELETE'), 'grants have no direct runtime access');
select ok(not has_function_privilege('authenticated','atum.cloud_file_grant_issue(uuid,jsonb)','EXECUTE')
  and not has_function_privilege('atum_drive_ingress','atum.cloud_controller_file_operation(uuid,text,uuid,jsonb)','EXECUTE'), 'owner/controller RPCs are service-only');
create temporary table fg as select pg_temp.issue('read','input','16100000-0000-4000-8000-000000000010') r;
select is(pg_temp.issue('read','input','16100000-0000-4000-8000-000000000010'),(select r from fg),'exact owner request replay returns the same grant');
select throws_ok($$select pg_temp.issue('read','changed','16100000-0000-4000-8000-000000000010')$$,'P0001','matrix_conflict','changed replay cannot retarget a grant');
create temporary table fa as select pg_temp.files(jsonb_build_object('operation','read','grantId',(select r->>'grantId' from fg))) r;
select is((select r->>'state' from fa),'active','the actual funded dispatched turn admits its owner read');
select is((select r->'authorization'->>'userId' from fa),'DriveUser-161','CS3 owner comes from the sole mapping');
select is((select r->'authorization'->>'etag' from fa),'original-version','read keeps the owner-selected version');
select ok(not (select r->'authorization' from fa)?'leafName','read authorization has no write destination');
select is(atum.cloud_controller_file_operation('16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
  jsonb_build_object('operation','read','grantId',(select r->>'grantId' from fg),'invocationId',gen_random_uuid()))->>'state','revoked','a different task cannot borrow the grant');
select throws_ok($$select atum.cloud_file_grant_issue(current_setting('f.owner')::uuid,jsonb_build_object('requestId',gen_random_uuid(),'agentPrincipal',current_setting('f.agent'),
 'roomId','!files:test','eventId','$files','mode','read','resource','{}'::jsonb,'etag','v','size',1))$$,'P0001','matrix_invalid','empty resource tuples are rejected');
select throws_ok($$select atum.cloud_file_grant_issue(current_setting('f.owner')::uuid,jsonb_build_object('requestId',gen_random_uuid(),'agentPrincipal',current_setting('f.agent'),
 'roomId','!files:test','eventId','$files','mode','read','resource','{"storage":"storage","space":"foreign","opaque":"file"}'::jsonb,'etag','v','size',1))$$,'P0001','matrix_denied','foreign personal spaces never get a grant');

create temporary table wg as select pg_temp.issue('create','parent') r;
create temporary table wa as select pg_temp.files(jsonb_build_object('operation','admit','grantId',(select r->>'grantId' from wg),'artifactId',gen_random_uuid(),'sha256',repeat('d',64),'size',12)) r;
select is((select r->>'state' from wa),'active','write payload is durably admitted before storage access');
select is((select r->'authorization'->'etag' from wa),'null'::jsonb,'conditional create retains its explicit absent base version');
select is((select r->'authorization'->>'size' from wa),'12','write authorization pins the admitted payload size');
select throws_ok($$select pg_temp.files(jsonb_build_object('operation','admit','grantId',(select r->>'grantId' from wg),'artifactId',gen_random_uuid(),'sha256',repeat('d',64),'size',12))$$,
 'P0001','matrix_conflict','lost admission response cannot cause a second write authorization');
select throws_ok($$select pg_temp.files(jsonb_build_object('operation','finish','grantId',(select r->>'grantId' from wg),'artifactId',(select r->>'artifactId' from wa),
 'admissionId',(select r->>'admissionId' from wa),'state','committed','receipt',jsonb_build_object('resource','{"storage":"storage","space":"personal","opaque":"new-file"}'::jsonb,'etag','new-version','size',12,'sha256',null)))$$,
 'P0001','matrix_invalid','null hashes cannot become committed evidence');
select is(pg_temp.files(jsonb_build_object('operation','finish','grantId',(select r->>'grantId' from wg),'artifactId',(select r->>'artifactId' from wa),
 'admissionId',(select r->>'admissionId' from wa),'state','committed','receipt',jsonb_build_object('resource','{"storage":"storage","space":"personal","opaque":"new-file"}'::jsonb,'etag','new-version','size',12,'sha256',repeat('d',64))))->>'state',
 'committed','verified conditional-write evidence is retained once');
create temporary table ug as select pg_temp.issue('create','other-parent') r;
create temporary table ua as select pg_temp.files(jsonb_build_object('operation','admit','grantId',(select r->>'grantId' from ug),'artifactId',gen_random_uuid(),'sha256',repeat('e',64),'size',12)) r;
select is(pg_temp.files(jsonb_build_object('operation','finish','grantId',(select r->>'grantId' from ug),'artifactId',(select r->>'artifactId' from ua),'admissionId',(select r->>'admissionId' from ua),'state','unknown'))->>'state',
 'unknown','lost upstream response remains durably unknown');
select is(pg_temp.files(jsonb_build_object('operation','check','grantId',(select r->>'grantId' from ug),'artifactId',(select r->>'artifactId' from ua),'admissionId',(select r->>'admissionId' from ua)))->>'state',
 'revoked','an unknown effect cannot authorize a repeated storage operation');
select is(pg_temp.files(jsonb_build_object('operation','finish','grantId',(select r->>'grantId' from ug),'artifactId',(select r->>'artifactId' from ua),
 'admissionId',(select r->>'admissionId' from ua),'state','committed','receipt',jsonb_build_object('resource','{"storage":"storage","space":"personal","opaque":"matching-file"}'::jsonb,
 'etag','matching-version','size',12,'sha256',repeat('e',64))))->>'state','unknown','matching bytes cannot convert an unknown writer into committed evidence');
create temporary table rg as select pg_temp.issue('replace','replace-file') r;
create temporary table ra as select pg_temp.files(jsonb_build_object('operation','admit','grantId',(select r->>'grantId' from rg),'artifactId',gen_random_uuid(),'sha256',repeat('f',64),'size',12)) r;
select throws_ok($$select pg_temp.issue('read','fifth')$$,'P0001','matrix_denied','one turn cannot exceed four resources');
select atum.cloud_stop_turn(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'!files:test','$files');
select is(pg_temp.files(jsonb_build_object('operation','read','grantId',(select r->>'grantId' from fg)))->>'state','revoked','stop immediately withdraws the next private read');
select is(pg_temp.files(jsonb_build_object('operation','check','grantId',(select r->>'grantId' from rg),'artifactId',(select r->>'artifactId' from ra),'admissionId',(select r->>'admissionId' from ra)))->>'state',
 'revoked','stop withdraws an admitted write before its next network step');
select is((select state from atum_private.cloud_artifacts where id=(select (r->>'artifactId')::uuid from ra)),'unknown','a stopped admitted effect retains uncertainty');
select * from finish();
rollback;
