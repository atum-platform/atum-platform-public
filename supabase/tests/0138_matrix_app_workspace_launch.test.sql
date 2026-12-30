begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(5);
select ok(has_function_privilege('service_role','atum.matrix_issue_app_launch_code_for_version(uuid,uuid,uuid,text,integer,text,text,text)','execute'),
  'verified MAS boundary may issue a version-bound launch');
select ok(not has_function_privilege('authenticated','atum.matrix_issue_app_launch_code_for_version(uuid,uuid,uuid,text,integer,text,text,text)','execute'),
  'legacy authenticated role cannot select a principal');
select ok(not has_function_privilege('anon','atum.matrix_issue_app_launch_code_for_version(uuid,uuid,uuid,text,integer,text,text,text)','execute'),
  'anonymous role cannot mint launch codes');
set local role service_role;
select throws_ok($$select atum.matrix_issue_app_launch_code_for_version(null,null,null,'home',0,repeat('a',64),'https://atum.example','https://app.example')$$,
  '22023','app_launch_invalid_request','missing actor/app/version is invalid');
reset role;
insert into atum.principals(id,kind,state) values('13800000-0000-4000-8000-000000000001','human','active');
insert into atum.principal_identities(issuer,subject,principal)
  values('https://mas.example.test','workspace-owner','13800000-0000-4000-8000-000000000001');
set local role service_role;
select throws_ok($$select atum.matrix_issue_app_launch_code_for_version('13800000-0000-4000-8000-000000000001',
  '13800000-0000-4000-8000-000000000002','13800000-0000-4000-8000-000000000003','home',0,repeat('a',64),'https://atum.example','https://app.example')$$,
  '42501','matrix_app_version_changed','absent app cannot satisfy expected version');
reset role;
select * from finish();
rollback;
