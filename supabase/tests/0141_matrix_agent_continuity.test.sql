begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(53);

-- The Matrix boundary owns canonical assistant rows but never adopts a legacy
-- auth.users row.  Keep the fixture deterministic so the SQL-only harness can
-- exercise it after a populated 0140 upgrade.
select has_column('atum','assistants','owner_principal','assistants carry a Matrix owner principal');
select has_column('atum','assistants','principal','assistants carry their stable Matrix agent principal');
select has_function('atum','matrix_agents_projection',array['uuid'],'Matrix agent projection is exposed');
select has_function('atum','matrix_read_agent_definition',array['uuid','uuid'],'Matrix definition reads are exposed');
select has_function('atum','matrix_write_agent_definition',array['uuid','uuid','bigint','bigint','text','text','jsonb'],'Matrix definition CAS is exposed');
select has_function('atum','matrix_agent_skill',array['uuid','uuid','text','text','integer'],'Matrix skill reservation boundary is exposed');
select ok(not has_table_privilege('service_role','atum_private.assistant_definitions','SELECT')
  and not has_table_privilege('service_role','atum_private.assistant_skill_bundles','SELECT'),
  'service role reaches private state only through the Matrix RPCs');
select ok(has_function_privilege('service_role','atum.matrix_agents_projection(uuid)','EXECUTE')
  and has_function_privilege('service_role','atum.matrix_read_agent_definition(uuid,uuid)','EXECUTE')
  and has_function_privilege('service_role','atum.matrix_write_agent_definition(uuid,uuid,bigint,bigint,text,text,jsonb)','EXECUTE')
  and has_function_privilege('service_role','atum.matrix_agent_skill(uuid,uuid,text,text,integer)','EXECUTE')
  and not has_function_privilege('authenticated','atum.matrix_agents_projection(uuid)','EXECUTE')
  and not has_function_privilege('anon','atum.matrix_agent_skill(uuid,uuid,text,text,integer)','EXECUTE'),
  'only the service authority can use Matrix continuity RPCs');

insert into atum.principals(id,kind,state) values
  ('14100000-0000-4000-8000-000000000001','human','active'),
  ('14100000-0000-4000-8000-000000000002','human','active'),
  ('14100000-0000-4000-8000-000000000003','human','active'),
  ('14100000-0000-4000-8000-000000000004','human','suspended');
insert into atum.principal_identities(issuer,subject,principal) values
  ('https://continuity.example.test','owner','14100000-0000-4000-8000-000000000001'),
  ('https://continuity.example.test','other','14100000-0000-4000-8000-000000000002'),
  ('https://continuity.example.test','quota','14100000-0000-4000-8000-000000000003'),
  ('https://continuity.example.test','suspended','14100000-0000-4000-8000-000000000004');

-- These are deliberate malformed direct rows.  They demonstrate that neither
-- a mixed owner nor an ownerless principal assistant can be persisted.
insert into auth.users(id,email) values ('14100000-0000-4000-8000-000000000011','legacy-141@example.test');
insert into atum.handles(user_id,handle,display_name,assistant_name,assistant_naming_state)
  values ('14100000-0000-4000-8000-000000000011','legacy-141','Legacy','Helper','done');
insert into atum.assistants(id,owner_user_id,identity_id,display_name,is_default)
  values ('14100000-0000-4000-8000-0000000000a1','14100000-0000-4000-8000-000000000011',
    '14100000-0000-4000-8000-0000000000b1','Legacy helper',false);
select throws_ok($$insert into atum.assistants(owner_user_id,owner_principal,principal,identity_id,display_name,is_default)
  values ('14100000-0000-4000-8000-000000000011','14100000-0000-4000-8000-000000000001',
    '14100000-0000-4000-8000-000000000002','14100000-0000-4000-8000-0000000000b2','mixed',false)$$,
  '23514',null,'a canonical assistant has exactly one owner domain');
select throws_ok($$insert into atum.assistants(principal,identity_id,display_name,is_default)
  values ('14100000-0000-4000-8000-000000000002','14100000-0000-4000-8000-0000000000b3','orphan',false)$$,
  '23514',null,'a principal assistant cannot be ownerless');
select throws_ok($$insert into atum.assistants(owner_principal,identity_id,display_name,is_default)
  values ('14100000-0000-4000-8000-000000000001','14100000-0000-4000-8000-0000000000b4','missing agent',false)$$,
  '23514',null,'a principal owner always binds a distinct Matrix agent');
select throws_ok($$update atum.assistants set owner_principal='14100000-0000-4000-8000-000000000001', owner_user_id=null,
  principal='14100000-0000-4000-8000-000000000002'
  where id='14100000-0000-4000-8000-0000000000a1'$$,
  '22023','agent_owner_is_immutable','a legacy assistant cannot be converted into a Matrix identity');

-- A catalog hash is protected content, not an owner-uploadable bundle.
insert into atum_private.catalog_items(kind,id,title,summary,detail,glyph,accent,source,sort_order,updated_reason) values
  ('skill','catalog-skill-141','{"vi":"Catalog"}'::jsonb,'{"vi":"Protected"}'::jsonb,
   '{"description":{"vi":"Protected"},"try_prompt":{"vi":"Try"},"needs":[]}'::jsonb,
   '★','blue','{"type":"catalog_bundle","sha256":"cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"}'::jsonb,0,'test fixture');
insert into atum_private.catalog_item_hashes(sha256,kind,item_id) values
  (repeat('c',64),'skill','catalog-skill-141');

set local role service_role;
select set_config('test.owner','14100000-0000-4000-8000-000000000001',true);
select set_config('test.other','14100000-0000-4000-8000-000000000002',true);
select set_config('test.quota_owner','14100000-0000-4000-8000-000000000003',true);
select set_config('test.agent',atum.matrix_assign_agent(current_setting('test.owner')::uuid,
  'https://continuity.example.test','owner-agent','@owner-agent:example.test')::text,true);
select is(atum.matrix_assign_agent(current_setting('test.owner')::uuid,
  'https://continuity.example.test','owner-agent','@owner-agent:example.test')::text,current_setting('test.agent'),
  'replayed provisioning returns the same Matrix agent');
select set_config('test.assistant',(select id::text from atum.assistants
  where owner_principal=current_setting('test.owner')::uuid),true);
select is((select count(*)::text from atum.assistants where owner_principal=current_setting('test.owner')::uuid),'1',
  'provisioning creates exactly one canonical default assistant');
select is((select principal::text from atum.assistants where id=current_setting('test.assistant')::uuid),current_setting('test.agent'),
  'the canonical assistant binds the provisioned Matrix agent');
select isnt((select principal::text from atum.assistants where id=current_setting('test.assistant')::uuid),current_setting('test.owner'),
  'owner and assistant principal are distinct');
select is((select is_default::text from atum.assistants where id=current_setting('test.assistant')::uuid),'true',
  'the provisioned Matrix assistant is the sole default');
select is((atum.matrix_agents_projection(current_setting('test.owner')::uuid))->0->>'id',current_setting('test.assistant'),
  'projection returns that stable canonical assistant');
select is((atum.matrix_agents_projection(current_setting('test.owner')::uuid))->0->>'principal',current_setting('test.agent'),
  'projection returns its Matrix principal binding');
select is((atum.matrix_read_agent_definition(current_setting('test.owner')::uuid,current_setting('test.assistant')::uuid))->>'definition_revision','0',
  'a newly provisioned assistant starts at definition revision zero');
select is((atum.matrix_read_agent_definition(current_setting('test.owner')::uuid,current_setting('test.assistant')::uuid))->'definition','null'::jsonb,
  'a newly provisioned assistant does not invent a definition');

-- The upgrade backfill applies to the actual pre-0141 MAS binding installed by
-- the harness, rather than a synthetic replacement of that historical state.
select is((select count(*)::text from atum.matrix_agents m left join atum.assistants a
  on a.owner_principal=m.owner and a.principal=m.principal
  where a.id is null),(0)::text,'every preexisting and new Matrix binding has a canonical assistant');
select is((select count(*)::text from atum.assistants a join atum.matrix_agents m
  on m.owner=a.owner_principal and m.principal=a.principal),
  (select count(*)::text from atum.matrix_agents),
  'every Matrix binding has exactly one relationally matched canonical assistant');
select ok(not (atum.desktop_assistants_projection('14100000-0000-4000-8000-000000000011')
  @> jsonb_build_array(jsonb_build_object('id',current_setting('test.assistant')::uuid))),
  'legacy desktop projection cannot see a Matrix-owned assistant');
select throws_ok($$select atum.desktop_read_assistant_definition('14100000-0000-4000-8000-000000000011',
  current_setting('test.assistant')::uuid)$$,'P0002','assistant_not_found',
  'legacy desktop definition read cannot see a Matrix-owned assistant');
select throws_ok($$select atum.matrix_read_agent_definition('14100000-0000-4000-8000-000000000001',
  '14100000-0000-4000-8000-0000000000a1')$$,'P0001','matrix_not_found',
  'Matrix definition read cannot see a legacy desktop assistant');
select throws_ok($$update atum.assistants set owner_principal='14100000-0000-4000-8000-000000000002'
  where id=current_setting('test.assistant')::uuid$$,'22023','agent_owner_is_immutable',
  'a Matrix owner cannot be reassigned');
select throws_ok($$update atum.assistants set identity_id=gen_random_uuid()
  where id=current_setting('test.assistant')::uuid$$,'22023','agent_owner_is_immutable',
  'a Matrix assistant identity cannot be replaced');

select set_config('test.definition',jsonb_build_object('schema_version',1,'soul','# Matrix owner',
  'model_alias','binh-minh','reasoning',null,'skills','[]'::jsonb)::text,true);
select is((atum.matrix_write_agent_definition(current_setting('test.owner')::uuid,current_setting('test.assistant')::uuid,
  0,1,'Matrix helper','🤖',current_setting('test.definition')::jsonb))->>'definition_revision','1',
  'initial definition write wins its compare-and-swap');
select is((atum.matrix_write_agent_definition(current_setting('test.owner')::uuid,current_setting('test.assistant')::uuid,
  0,1,'Matrix helper','🤖',current_setting('test.definition')::jsonb))->>'definition_revision','1',
  'identical lost-acknowledgement replay is idempotent');
select throws_ok($$select atum.matrix_write_agent_definition('14100000-0000-4000-8000-000000000001',
  current_setting('test.assistant')::uuid,0,1,'Matrix helper','🤖',
  jsonb_build_object('schema_version',1,'soul','changed','model_alias','binh-minh','reasoning',null,'skills','[]'::jsonb))$$,
  'PT409','revision_conflict','a stale distinct definition loses with HTTP conflict');
select is((select definition_revision::text from atum.assistants where id=current_setting('test.assistant')::uuid),'1',
  'stale CAS preserves the winning definition revision');
select throws_ok($$select atum.matrix_read_agent_definition('14100000-0000-4000-8000-000000000002',
  current_setting('test.assistant')::uuid)$$,'P0001','matrix_not_found','another Matrix owner cannot read this assistant');
select throws_ok($$select atum.matrix_read_agent_definition('14100000-0000-4000-8000-000000000001',
  '14100000-0000-4000-8000-0000000000ff')$$,'P0001','matrix_not_found','a missing Matrix assistant fails closed');
select throws_ok($$select atum.matrix_write_agent_definition('14100000-0000-4000-8000-000000000001',
  current_setting('test.assistant')::uuid,1,1,'Matrix helper','🤖','{"not":"a definition"}'::jsonb)$$,
  'P0001','matrix_invalid','malformed definition data is rejected before writing');

select set_config('test.other_agent',atum.matrix_assign_agent(current_setting('test.other')::uuid,
  'https://continuity.example.test','other-agent','@other-agent:example.test')::text,true);
select set_config('test.other_assistant',(select id::text from atum.assistants
  where owner_principal=current_setting('test.other')::uuid),true);
select is((atum.matrix_agent_skill(current_setting('test.other')::uuid,current_setting('test.other_assistant')::uuid,
  repeat('b',64),'reserve',19))->>'sha256',repeat('b',64),'another Matrix owner can reserve its own bundle');
select is((atum.matrix_agent_skill(current_setting('test.other')::uuid,current_setting('test.other_assistant')::uuid,
  repeat('b',64),'confirm',19))->>'sha256',repeat('b',64),'another Matrix owner can confirm its own bundle');
select throws_ok($$select atum.matrix_write_agent_definition('14100000-0000-4000-8000-000000000001',current_setting('test.assistant')::uuid,
  1,2,'Matrix helper','🤖',jsonb_build_object('schema_version',1,'soul','# Matrix owner','model_alias','binh-minh','reasoning',null,
  'skills',jsonb_build_array(jsonb_build_object('name','other/private','sha256',repeat('b',64)))))$$,
  'PT409','content_unavailable','another owner''s confirmed bytes are unavailable to this definition');

select is((atum.matrix_agent_skill(current_setting('test.owner')::uuid,current_setting('test.assistant')::uuid,repeat('a',64),'reserve',17))->>'storage_path',
  'p/'||current_setting('test.owner')||'/'||repeat('a',64)||'.json','reservation derives a principal-scoped immutable path');
select throws_ok($$select atum.matrix_agent_skill('14100000-0000-4000-8000-000000000001',current_setting('test.assistant')::uuid,
  repeat('a',64),'read')$$,'PT409','content_unavailable','unconfirmed reservation cannot be read');
select throws_ok($$select atum.matrix_write_agent_definition('14100000-0000-4000-8000-000000000001',current_setting('test.assistant')::uuid,
  1,2,'Matrix helper','🤖',jsonb_build_object('schema_version',1,'soul','# Matrix owner','model_alias','binh-minh','reasoning',null,
  'skills',jsonb_build_array(jsonb_build_object('name','owner/custom','sha256',repeat('a',64)))))$$,
  'PT409','content_unavailable','unconfirmed bytes cannot enter a definition');
select throws_ok($$select atum.matrix_agent_skill('14100000-0000-4000-8000-000000000001',current_setting('test.assistant')::uuid,
  repeat('a',64),'confirm',18)$$,'P0001','matrix_invalid','confirmation must match the reserved byte count');
select is((atum.matrix_agent_skill(current_setting('test.owner')::uuid,current_setting('test.assistant')::uuid,repeat('a',64),'confirm',17))->>'sha256',repeat('a',64),
  'matching immutable upload confirmation succeeds');
select is((atum.matrix_agent_skill(current_setting('test.owner')::uuid,current_setting('test.assistant')::uuid,repeat('a',64),'read'))->>'storage_path',
  'p/'||current_setting('test.owner')||'/'||repeat('a',64)||'.json','confirmed content can be read through the same derived path');
select is((atum.matrix_write_agent_definition(current_setting('test.owner')::uuid,current_setting('test.assistant')::uuid,
  1,2,'Matrix helper','🤖',jsonb_build_object('schema_version',1,'soul','# Matrix owner','model_alias','binh-minh','reasoning',null,
  'skills',jsonb_build_array(jsonb_build_object('name','owner/custom','sha256',repeat('a',64))))))->>'definition_revision','2',
  'confirmed owner bytes can enter the canonical definition');
select throws_ok($$select atum.matrix_agent_skill('14100000-0000-4000-8000-000000000001',current_setting('test.assistant')::uuid,
  repeat('c',64),'reserve',1)$$,'PT409','catalog_owned','catalog-owned protected bytes are never reservable');
select throws_ok($$select atum.matrix_agent_skill('14100000-0000-4000-8000-000000000001',current_setting('test.assistant')::uuid,
  repeat('c',64),'read')$$,'PT409','catalog_owned','catalog-owned protected bytes are never readable');
select throws_ok($$select atum.matrix_write_agent_definition('14100000-0000-4000-8000-000000000001',current_setting('test.assistant')::uuid,
  2,2,'Matrix helper','🤖',jsonb_build_object('schema_version',1,'soul','# Matrix owner','model_alias','binh-minh','reasoning',null,
  'skills',jsonb_build_array(jsonb_build_object('name','catalog/protected','sha256',repeat('c',64)))))$$,
  'PT409','catalog_owned','catalog bytes cannot be smuggled through definition CAS');

select set_config('test.quota_agent',atum.matrix_assign_agent(current_setting('test.quota_owner')::uuid,
  'https://continuity.example.test','quota-agent','@quota-agent:example.test')::text,true);
select set_config('test.quota_assistant',(select id::text from atum.assistants where owner_principal=current_setting('test.quota_owner')::uuid),true);
reset role;
insert into atum_private.assistant_skill_bundles(owner_principal,sha256,byte_size,available)
  select current_setting('test.quota_owner')::uuid,lpad(to_hex(value),64,'0'),3145728,true from generate_series(1,42) value;
set local role service_role;
select throws_ok($$select atum.matrix_agent_skill('14100000-0000-4000-8000-000000000003',current_setting('test.quota_assistant')::uuid,
  repeat('f',64),'reserve',2097153)$$,'PT409','matrix_quota','the owner-wide 128 MiB Matrix quota is enforced');
select throws_ok($$select atum.matrix_agent_skill('14100000-0000-4000-8000-000000000002',current_setting('test.assistant')::uuid,
  repeat('a',64),'read')$$,'P0001','matrix_not_found','another owner cannot read a confirmed bundle');

reset role;
update atum.principals set state='suspended' where id='14100000-0000-4000-8000-000000000001';
set local role service_role;
select throws_ok($$select atum.matrix_agents_projection('14100000-0000-4000-8000-000000000001')$$,
  'P0001','matrix_denied','suspended Matrix owner is denied');
reset role;
update atum.principals set state='active' where id='14100000-0000-4000-8000-000000000001';
update atum.principals set state='suspended' where id=current_setting('test.agent')::uuid;
set local role service_role;
select throws_ok($$select atum.matrix_read_agent_definition('14100000-0000-4000-8000-000000000001',current_setting('test.assistant')::uuid)$$,
  'P0001','matrix_denied','suspended Matrix agent is denied');
reset role;
set local role anon;
select throws_ok($$select atum.matrix_agents_projection(null)$$,'42501','permission denied for function matrix_agents_projection','anonymous callers cannot choose a Matrix owner');
reset role;

select * from finish();
rollback;
