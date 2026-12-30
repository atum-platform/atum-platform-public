begin;
create extension if not exists pgtap with schema extensions;
select plan(31);

select has_column('atum', 'assistants', 'identity_revision', 'identity revision is server-owned');
select has_column('atum', 'assistants', 'definition_revision', 'definition revision is server-owned');
select has_table('atum_private', 'assistant_definitions', 'definitions use the private schema');
select ok(not has_table_privilege('service_role', 'atum_private.assistant_definitions', 'SELECT'),
  'service callers use the definition RPC rather than the private table');
select ok(
  has_function_privilege('service_role', 'atum.desktop_read_assistant_definition(uuid,uuid)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.desktop_write_assistant_definition(uuid,uuid,bigint,bigint,text,text,jsonb)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.desktop_read_assistant_definition(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.desktop_write_assistant_definition(uuid,uuid,bigint,bigint,text,text,jsonb)', 'EXECUTE'),
  'definition RPCs are service-only'
);

insert into auth.users(id,instance_id,aud,role,email,encrypted_password,email_confirmed_at,
  raw_app_meta_data,raw_user_meta_data,created_at,updated_at) values
('10300000-0000-4000-8000-000000000001','00000000-0000-0000-0000-000000000000','authenticated','authenticated','port-owner@example.test','',now(),'{}','{}',now(),now()),
('10300000-0000-4000-8000-000000000002','00000000-0000-0000-0000-000000000000','authenticated','authenticated','port-other@example.test','',now(),'{}','{}',now(),now());
insert into atum.handles(user_id,handle,display_name,assistant_name,assistant_naming_state) values
('10300000-0000-4000-8000-000000000001','port-owner-103','Owner','Helper','done'),
('10300000-0000-4000-8000-000000000002','port-other-103','Other','Helper','done');

select is((atum.desktop_register_assistant('10300000-0000-4000-8000-000000000001',
  '10300000-0000-4000-8000-000000000011','Writer','✍️',false,1))->>'outcome',
  'registered', 'owner registers a named portable assistant');
select is((atum.desktop_register_assistant('10300000-0000-4000-8000-000000000002',
  '10300000-0000-4000-8000-000000000021','Other Writer','📝',false,1))->>'outcome',
  'registered', 'another owner gets an independent assistant');

select ok(
  atum_private.valid_assistant_definition(jsonb_build_object(
    'schema_version',1,'soul','# Writer','model_alias','binh-minh',
    'reasoning',jsonb_build_object('enabled',true,'effort','medium'),
    'skills',jsonb_build_array(jsonb_build_object('name','writing/example','sha256',repeat('a',64)))
  )), 'the exact v1 definition is accepted');
select ok(not atum_private.valid_assistant_definition(jsonb_build_object(
  'schema_version',1,'soul','x','model_alias','binh-minh','reasoning',null,'skills','[]'::jsonb,'api_key','never'
)), 'extra configuration blobs are refused');
select ok(not atum_private.valid_assistant_definition(jsonb_build_object(
  'schema_version',1,'soul','x','model_alias','binh-minh','reasoning',null,'skills',null
)), 'a malformed skills array is refused');
select ok(not atum_private.valid_assistant_definition(jsonb_build_object(
  'schema_version',1,'soul','x','model_alias','binh-minh',
  'reasoning',jsonb_build_object('enabled','true','effort','medium'),'skills','[]'::jsonb
)), 'reasoning enabled must be a JSON boolean');
select ok(not atum_private.valid_assistant_definition(jsonb_build_object(
  'schema_version',1,'soul','x','model_alias','binh-minh','reasoning',null,
  'skills',jsonb_build_array(jsonb_build_object('name','writing//example','sha256',repeat('a',64)))
)), 'empty skill path segments are refused');
select ok(not atum_private.valid_assistant_definition(jsonb_build_object(
  'schema_version',1,'soul','x','model_alias','binh-minh','reasoning',null,
  'skills',jsonb_build_array(jsonb_build_object('name','writing/../example','sha256',repeat('a',64)))
)), 'skill traversal is refused');
select ok(not atum_private.valid_assistant_definition(jsonb_build_object(
  'schema_version',1,'soul','x','model_alias','binh-minh','reasoning',null,
  'skills',jsonb_build_array(jsonb_build_object('name','writing/example','sha256',repeat('A',64)))
)), 'only lowercase sha256 digests are accepted');
select ok(not atum_private.valid_assistant_definition(jsonb_build_object(
  'schema_version',1,'soul','x','model_alias','binh-minh','reasoning',null,
  'skills',jsonb_build_array(
    jsonb_build_object('name','writing/example','sha256',repeat('a',64)),
    jsonb_build_object('name','writing/example','sha256',repeat('b',64))
  )
)), 'duplicate skill references are refused');

select is((atum.desktop_write_assistant_definition(
  '10300000-0000-4000-8000-000000000001',
  (select id from atum.assistants where identity_id='10300000-0000-4000-8000-000000000011'),
  0,1,'Writer','✍️',
  jsonb_build_object('schema_version',1,'soul','# Writer','model_alias','binh-minh',
    'reasoning',jsonb_build_object('enabled',true,'effort','medium'),'skills','[]'::jsonb)
))->>'definition_revision', '1', 'first definition gets revision one');
select is((atum.desktop_write_assistant_definition(
  '10300000-0000-4000-8000-000000000001',
  (select id from atum.assistants where identity_id='10300000-0000-4000-8000-000000000011'),
  0,1,'Writer','✍️',
  jsonb_build_object('schema_version',1,'soul','# Writer','model_alias','binh-minh',
    'reasoning',jsonb_build_object('enabled',true,'effort','medium'),'skills','[]'::jsonb)
))->>'definition_revision', '1', 'lost-response replay returns the accepted snapshot');
select is((select definition_revision from atum.assistants
  where identity_id='10300000-0000-4000-8000-000000000011'), 1::bigint,
  'replay does not advance the definition revision');
select throws_ok(
  'select atum.desktop_write_assistant_definition(''10300000-0000-4000-8000-000000000001'', (select id from atum.assistants where identity_id=''10300000-0000-4000-8000-000000000011''), 0,1,''Writer'',''✍️'', jsonb_build_object(''schema_version'',1,''soul'',''changed'',''model_alias'',''binh-minh'',''reasoning'',null,''skills'',''[]''::jsonb))',
  'PT409', 'revision_conflict', 'a stale draft with different content conflicts');
select throws_ok($$select atum.desktop_retire_assistant('10300000-0000-4000-8000-000000000001','10300000-0000-4000-8000-000000000011',2)$$,
  'PT409','revision_conflict','legacy retirement of a portable agent conflicts without retries');
select throws_ok($$select atum.desktop_retire_assistant_v2('10300000-0000-4000-8000-000000000001','10300000-0000-4000-8000-000000000011',0)$$,
  'PT409','revision_conflict','stale portable retirement conflicts without retries');
select is((select status from atum.assistants where identity_id='10300000-0000-4000-8000-000000000011'),'active',
  'failed retirements preserve the active agent');
select is((atum.desktop_write_assistant_definition(
  '10300000-0000-4000-8000-000000000001',
  (select id from atum.assistants where identity_id='10300000-0000-4000-8000-000000000011'),
  1,1,'Writer Two','✍️',
  jsonb_build_object('schema_version',1,'soul','# Writer Two','model_alias','nguyet-thuc','reasoning',null,'skills','[]'::jsonb)
))->>'identity_revision', '2', 'definition CAS records an identity edit on its clock');
select throws_ok(
  'select atum.desktop_read_assistant_definition(''10300000-0000-4000-8000-000000000002'', (select id from atum.assistants where identity_id=''10300000-0000-4000-8000-000000000011''))',
  'P0002', 'assistant_not_found', 'another owner cannot read this private definition');

select is((atum.desktop_register_assistant('10300000-0000-4000-8000-000000000001',
  '10300000-0000-4000-8000-000000000031','Retired','🪦',false,1))->>'outcome',
  'registered', 'a separate agent is available to retire');
select is((atum.desktop_retire_assistant('10300000-0000-4000-8000-000000000001',
  '10300000-0000-4000-8000-000000000031',2))->>'outcome',
  'retired', 'legacy retirement works for metadata-only agents');
select is((atum.desktop_register_assistant('10300000-0000-4000-8000-000000000001',
  '10300000-0000-4000-8000-000000000031','Retired','🪦',false,999))->>'outcome',
  'stale', 'a high legacy counter cannot reactivate a retired identity');
select is((select status from atum.assistants where identity_id='10300000-0000-4000-8000-000000000031'),
  'retired', 'the retired status remains sticky');

select is((atum.desktop_register_assistant('10300000-0000-4000-8000-000000000001',
  '10300000-0000-4000-8000-000000000041','Atum','',true,1))->>'outcome',
  'registered', 'the default identity is registered independently');
select throws_ok(
  'select atum.desktop_retire_assistant_v2(''10300000-0000-4000-8000-000000000001'', ''10300000-0000-4000-8000-000000000041'', 1)',
  '22023', 'default_cannot_be_retired', 'portable retirement preserves default adoption');
select is((select count(*) from atum.assistants
  where owner_user_id='10300000-0000-4000-8000-000000000001' and is_default), 1::bigint,
  'there is still exactly one default assistant');

select * from finish();
rollback;
