begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(42);

select ok((select relrowsecurity from pg_class where oid='atum.app_subjects'::regclass)
  and (select relrowsecurity from pg_class where oid='atum.app_installations'::regclass), 'canonical tables retain RLS');
select ok(not has_table_privilege('service_role','atum.app_installations','INSERT')
  and not has_table_privilege('service_role','atum.app_subjects','SELECT'), 'runtime gains no direct table authority');
select ok(has_function_privilege('service_role','atum.matrix_app_installation(uuid,uuid)','EXECUTE'), 'service may resolve Matrix app identity');
select ok(not has_function_privilege('anon','atum.matrix_app_installation(uuid,uuid)','EXECUTE')
  and not has_function_privilege('authenticated','atum.matrix_app_installation(uuid,uuid)','EXECUTE'), 'browsers cannot select a principal');
select ok((select prosecdef and proconfig @> array['search_path=""'] from pg_proc
  where oid='atum.matrix_app_installation(uuid,uuid)'::regprocedure), 'RPC pins definer search path');

insert into atum.principals(id,kind,state) values
  ('13400000-0000-4000-8000-000000000001','human','active'),
  ('13400000-0000-4000-8000-000000000002','human','active'),
  ('13400000-0000-4000-8000-000000000003','agent','active'),
  ('13400000-0000-4000-8000-000000000004','human','suspended'),
  ('13400000-0000-4000-8000-000000000005','human','active');
insert into atum.principal_identities(issuer,subject,principal)
  select 'https://mas.example.test',id::text,id from atum.principals where id::text like '13400000%'
  and id<>'13400000-0000-4000-8000-000000000005';
insert into atum.apps(id,slug,display_name,verification_tier) values
  ('13400000-0000-4000-8000-000000000010','matrix-app-one','Matrix app one','unverified'),
  ('13400000-0000-4000-8000-000000000020','matrix-app-two','Matrix app two','unverified');
insert into atum.app_versions(id,app_id,version,runtime_kind,protocol_version,config_digest,
  status,conformance_status,conformance_evidence_digest) values
  ('13400000-0000-4000-8000-000000000011','13400000-0000-4000-8000-000000000010','1.0.0','internal',2,repeat('1',64),'approved','passed',repeat('2',64)),
  ('13400000-0000-4000-8000-000000000021','13400000-0000-4000-8000-000000000020','1.0.0','internal',2,repeat('3',64),'approved','passed',repeat('4',64));
update atum.apps set active_version_id='13400000-0000-4000-8000-000000000011',status='active' where id='13400000-0000-4000-8000-000000000010';
update atum.apps set active_version_id='13400000-0000-4000-8000-000000000021',status='active' where id='13400000-0000-4000-8000-000000000020';
select set_config('test.auth_count',(select count(*)::text from auth.users),true);
select set_config('test.link_count',(select count(*)::text from atum.app_account_links),true);
select set_config('test.launch_count',(select count(*)::text from atum.app_launch_codes),true);

set local role service_role;
select set_config('test.matrix_app_first',(select row_to_json(r)::text from atum.matrix_app_installation(
  '13400000-0000-4000-8000-000000000001','13400000-0000-4000-8000-000000000010') r),true);
select is((select row_to_json(r)::text from atum.matrix_app_installation(
  '13400000-0000-4000-8000-000000000001','13400000-0000-4000-8000-000000000010') r),current_setting('test.matrix_app_first'), 'retry returns the exact installation and pairwise subject');
select isnt((select subject_token from atum.matrix_app_installation(
  '13400000-0000-4000-8000-000000000002','13400000-0000-4000-8000-000000000010')),
  current_setting('test.matrix_app_first')::jsonb->>'subject_token', 'another principal gets an independent identity');
select isnt((select subject_token from atum.matrix_app_installation(
  '13400000-0000-4000-8000-000000000001','13400000-0000-4000-8000-000000000020')),
  current_setting('test.matrix_app_first')::jsonb->>'subject_token', 'another app gets an unlinkable pairwise identity');
select throws_ok($$select atum.matrix_app_installation(null,'13400000-0000-4000-8000-000000000010')$$,'P0001','matrix_invalid','null owner rejected');
select throws_ok($$select atum.matrix_app_installation('13400000-0000-4000-8000-000000000001',null)$$,'P0001','matrix_invalid','null app rejected');
select throws_ok($$select atum.matrix_app_installation('13400000-0000-4000-8000-000000000003','13400000-0000-4000-8000-000000000010')$$,'P0001','matrix_denied','agent cannot install as a human');
select throws_ok($$select atum.matrix_app_installation('13400000-0000-4000-8000-000000000004','13400000-0000-4000-8000-000000000010')$$,'P0001','matrix_denied','suspended principal denied');
select throws_ok($$select atum.matrix_app_installation('13400000-0000-4000-8000-000000000005','13400000-0000-4000-8000-000000000010')$$,'P0001','matrix_denied','unmapped human denied');
select throws_ok($$select atum.matrix_app_installation('13400000-0000-4000-8000-000000000099','13400000-0000-4000-8000-000000000010')$$,'P0001','matrix_denied','missing principal denied');
select throws_ok($$select atum.matrix_app_installation('13400000-0000-4000-8000-000000000001','13400000-0000-4000-8000-000000000099')$$,'P0001','matrix_denied','missing app denied');
reset role;

select ok(current_setting('test.matrix_app_first')::jsonb->>'subject_token' ~ '^ps_[A-Za-z0-9_-]{43}$', 'partner token keeps the existing opaque wire format');
select is((select count(*)::text from auth.users),current_setting('test.auth_count'), 'no shadow auth user created');
select is((select count(*)::text from atum.app_account_links),current_setting('test.link_count'), 'identity preparation does not link an account');
select is((select count(*)::text from atum.app_launch_codes),current_setting('test.launch_count'), 'identity preparation does not authorize a launch');
select is((select count(*)::integer from atum.app_identity_events where app_id='13400000-0000-4000-8000-000000000010'),4,'two creations have exactly four canonical receipts despite retry');
select ok(not exists(select 1 from atum.app_installations where principal is not null and user_id is not null), 'Matrix installations have no legacy owner');
select is((select link_epoch from atum.app_installations where id=(current_setting('test.matrix_app_first')::jsonb->>'installation_id')::uuid),0,'identity is not a linked epoch');

-- Deliberately collide IDs: this is not permission to reuse the legacy row.
insert into auth.users(id,email,created_at,updated_at) values
  ('13400000-0000-4000-8000-000000000001','legacy-matrix-probe@example.test',now(),now()),
  ('13400000-0000-4000-8000-000000000002','legacy-matrix-probe-two@example.test',now(),now());
select set_config('test.legacy_app',(select row_to_json(r)::text from atum.resolve_or_create_app_installation(
  '13400000-0000-4000-8000-000000000010','13400000-0000-4000-8000-000000000001') r),true);
select isnt(current_setting('test.legacy_app')::jsonb->>'subject_token',current_setting('test.matrix_app_first')::jsonb->>'subject_token','same UUID in different identity domains is never an account bridge');
select is((select row_to_json(r)::text from atum.resolve_or_create_app_installation(
  '13400000-0000-4000-8000-000000000010','13400000-0000-4000-8000-000000000001') r),current_setting('test.legacy_app'), 'legacy resolver remains stable');
select throws_ok($$insert into atum.app_subjects(app_id,user_id,principal,subject_token) values(
  '13400000-0000-4000-8000-000000000010','13400000-0000-4000-8000-000000000001',
  '13400000-0000-4000-8000-000000000001',atum.new_pairwise_subject_token())$$,'23514',null,'mixed owner domains rejected');
select throws_ok($$insert into atum.app_subjects(app_id,subject_token) values(
  '13400000-0000-4000-8000-000000000010',atum.new_pairwise_subject_token())$$,'23514',null,'active ownerless subject rejected');
select throws_ok($$update atum.app_subjects set principal='13400000-0000-4000-8000-000000000002'
  where id=(current_setting('test.matrix_app_first')::jsonb->>'app_subject_id')::uuid$$,'22023','app_principal_owner_is_immutable','Matrix subject cannot be reassigned');
select throws_ok($$update atum.app_installations set principal='13400000-0000-4000-8000-000000000002'
  where id=(current_setting('test.matrix_app_first')::jsonb->>'installation_id')::uuid$$,'22023','app_principal_owner_is_immutable','Matrix installation cannot be reassigned');
select throws_ok($$update atum.app_subjects set principal='13400000-0000-4000-8000-000000000001',user_id=null
  where id=(current_setting('test.legacy_app')::jsonb->>'app_subject_id')::uuid$$,'22023','app_principal_owner_is_immutable','legacy subject cannot be converted');
select throws_ok($$update atum.app_subjects set principal=null,user_id='13400000-0000-4000-8000-000000000001'
  where id=(current_setting('test.matrix_app_first')::jsonb->>'app_subject_id')::uuid$$,'22023','app_principal_owner_is_immutable','Matrix subject cannot become a legacy account');
select throws_ok($$update atum.app_subjects set principal=null
  where id=(current_setting('test.matrix_app_first')::jsonb->>'app_subject_id')::uuid$$,'22023','app_principal_owner_is_immutable','clearing a principal without retirement is rejected');

-- Fresh subjects avoid unique(subject_id) masking a missing composite FK.
insert into atum.app_subjects(id,app_id,principal,subject_token) values
 ('13400000-0000-4000-8000-000000000050','13400000-0000-4000-8000-000000000010','13400000-0000-4000-8000-000000000005',atum.new_pairwise_subject_token());
select throws_ok($$insert into atum.app_installations(app_id,principal,subject_id) values(
  '13400000-0000-4000-8000-000000000010','13400000-0000-4000-8000-000000000004','13400000-0000-4000-8000-000000000050')$$,'23503',null,'wrong principal cannot exploit nullable legacy FK');
select throws_ok($$insert into atum.app_installations(app_id,principal,subject_id) values(
  '13400000-0000-4000-8000-000000000020','13400000-0000-4000-8000-000000000005','13400000-0000-4000-8000-000000000050')$$,'23503',null,'subject cannot cross apps');
select throws_ok($$insert into atum.app_installations(app_id,user_id,subject_id) values(
  '13400000-0000-4000-8000-000000000010','13400000-0000-4000-8000-000000000002','13400000-0000-4000-8000-000000000050')$$,'23503',null,'legacy installation cannot claim Matrix subject');
select throws_ok($$insert into atum.app_installations(app_id,subject_id,status,deleted_at) values(
  '13400000-0000-4000-8000-000000000020','13400000-0000-4000-8000-000000000050','deleted',now())$$,'23503',null,'even ownerless tombstone must bind the correct app');
insert into atum.principal_identities values('https://mas.example.test','orphan-owner','13400000-0000-4000-8000-000000000005');
select throws_ok($$select atum.matrix_app_installation('13400000-0000-4000-8000-000000000005','13400000-0000-4000-8000-000000000010')$$,'P0001','matrix_conflict','incomplete persisted identity fails closed instead of being adopted');
select throws_ok(format('select atum.matrix_app_installation(%L,%L)',
  '13400000-0000-4000-8000-000000000001',(select id from atum.apps where status='active' and active_version_id is null limit 1)),
  'P0001','matrix_denied','unversioned legacy compatibility apps do not become Matrix-enabled');

update atum.app_installations set status='revoked',revoked_at=now()
  where id=(current_setting('test.matrix_app_first')::jsonb->>'installation_id')::uuid;
select throws_ok($$select atum.matrix_app_installation('13400000-0000-4000-8000-000000000001','13400000-0000-4000-8000-000000000010')$$,'P0001','matrix_denied','lookup does not silently reconnect');
select is((select status from atum.app_installations where id=(current_setting('test.matrix_app_first')::jsonb->>'installation_id')::uuid),'revoked','revoked identity remains revoked');
update atum.apps set status='disabled',disabled_at=now(),disabled_reason='test disabled' where id='13400000-0000-4000-8000-000000000020';
select throws_ok($$select atum.matrix_app_installation('13400000-0000-4000-8000-000000000001','13400000-0000-4000-8000-000000000020')$$,'P0001','matrix_denied','disabled app denied even with existing identity');
set local role anon;
select throws_ok($$select atum.matrix_app_installation(null,null)$$,'42501','permission denied for function matrix_app_installation','anonymous caller denied before validation');
reset role;
set local role authenticated;
select throws_ok($$select atum.matrix_app_installation(null,null)$$,'42501','permission denied for function matrix_app_installation','browser cannot call service authority');
reset role;
select * from finish();
rollback;
