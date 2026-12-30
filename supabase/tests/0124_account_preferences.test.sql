begin;
create extension if not exists pgtap with schema extensions;
select plan(23);

select has_table('atum_private', 'account_preferences', 'preferences use a private account ledger');
select ok(not has_table_privilege('service_role', 'atum_private.account_preferences', 'SELECT'), 'service callers cannot read preferences directly');
select ok(has_function_privilege('service_role', 'atum.desktop_read_account_preferences(uuid)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.desktop_write_account_preferences(uuid,bigint,jsonb)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.desktop_write_account_preferences(uuid,bigint,jsonb)', 'EXECUTE'), 'preferences RPCs are service-only');
select ok(atum_private.valid_account_preferences('{"schema_version":1}'::jsonb), 'the sparse v1 snapshot is valid');
select ok(atum_private.valid_account_preferences('{"schema_version":1,"app":{"language":"vi","appearance_mode":"dark","text_size_percent":125,"notifications":{"enabled":true,"kinds":{"approval":true,"input":false,"turnDone":true,"turnError":true,"backgroundDone":false,"credits":true}},"completion_sound_variant":14,"pet_roaming":false}}'::jsonb), 'the exact app settings shape is valid');
select ok(not atum_private.valid_account_preferences('{"schema_version":1,"account_id":"forged"}'::jsonb), 'unknown authority keys are rejected');
select ok(not atum_private.valid_account_preferences('{"schema_version":1,"app":{"notifications":{"enabled":true,"kinds":{"approval":true}}}}'::jsonb), 'partial notification kinds are rejected');
select ok(not atum_private.valid_account_preferences('{"schema_version":1,"roster":{"pins":["12400000-0000-4000-8000-0000000000a1","12400000-0000-4000-8000-0000000000a1"]}}'::jsonb), 'arrays must be unique');
select ok(not atum_private.valid_account_preferences('{"schema_version":1,"assistants":{"12400000-0000-4000-8000-0000000000a1":{"pet":{"ref":{"kind":"catalog","item_id":"Not-Lowercase"},"enabled":true,"scale":1}}}}'::jsonb), 'catalog slugs are strict lowercase');
select ok(not atum_private.valid_account_preferences(jsonb_build_object('schema_version',1,'app',jsonb_build_object('language',repeat('x',32768)))), 'snapshots larger than 32 KiB are rejected');

insert into auth.users(id,instance_id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data,created_at,updated_at) values
('12400000-0000-4000-8000-000000000001','00000000-0000-0000-0000-000000000000','authenticated','authenticated','preferences-owner@example.test','',now(),'{}','{}',now(),now()),
('12400000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000000','authenticated','authenticated','preferences-other@example.test','',now(),'{}','{}',now(),now());
insert into atum.handles(user_id,handle,display_name,assistant_name,assistant_naming_state) values
('12400000-0000-4000-8000-000000000001','preferences-owner','Owner','Helper','done'),
('12400000-0000-4000-8000-000000000002','preferences-other','Other','Helper','done');
insert into atum.assistants(id,owner_user_id,identity_id,display_name,avatar,is_default,lifecycle_revision,status) values
('12400000-0000-4000-8000-0000000000a1','12400000-0000-4000-8000-000000000001','12400000-0000-4000-8000-000000000011','Writer','✍️',false,1,'active'),
('12400000-0000-4000-8000-0000000000a2','12400000-0000-4000-8000-000000000002','12400000-0000-4000-8000-000000000012','Other','✍️',false,1,'active');
insert into atum.conversations(id,user_id) values
('12400000-0000-4000-8000-0000000000c1','12400000-0000-4000-8000-000000000001'),
('12400000-0000-4000-8000-0000000000c2','12400000-0000-4000-8000-000000000002');

select is((atum.desktop_read_account_preferences('12400000-0000-4000-8000-000000000001'))->>'account_id', '12400000-0000-4000-8000-000000000001', 'read derives the account id from the RPC target');
select is((atum.desktop_read_account_preferences('12400000-0000-4000-8000-000000000001'))->>'revision', '0', 'absent preferences start at revision zero');
select is((atum.desktop_read_account_preferences('12400000-0000-4000-8000-000000000001'))->'snapshot', '{"schema_version":1}'::jsonb, 'absent preferences return the v1 sparse snapshot');

create temporary table saved_preferences as select atum.desktop_write_account_preferences(
  '12400000-0000-4000-8000-000000000001',0,
  '{"schema_version":1,"roster":{"pins":["12400000-0000-4000-8000-0000000000a1"],"order":[]},"chat_pins":["12400000-0000-4000-8000-0000000000c1"],"assistants":{"12400000-0000-4000-8000-0000000000a1":{"pet":{"ref":{"kind":"personal","pet_id":"12400000-0000-4000-8000-0000000000f1"},"enabled":true,"scale":1.5}}}}'::jsonb) result;
select is((select result->>'revision' from saved_preferences), '1', 'first write advances the revision');
select is((select result->>'account_id' from saved_preferences), '12400000-0000-4000-8000-000000000001', 'writes retain the immutable account id');
select throws_ok($$select atum.desktop_write_account_preferences('12400000-0000-4000-8000-000000000001',0,'{"schema_version":1}'::jsonb)$$, 'PT409', 'revision_conflict', 'a stale preferences write conflicts without retry');
select is(atum.desktop_read_account_preferences('12400000-0000-4000-8000-000000000001'), (select result from saved_preferences), 'the CAS conflict preserves the accepted snapshot');
select throws_ok($$select atum.desktop_write_account_preferences('12400000-0000-4000-8000-000000000001',1,'{"schema_version":1,"assistants":{"12400000-0000-4000-8000-0000000000a2":{"pet":{"ref":null,"enabled":true,"scale":1}}}}'::jsonb)$$, 'P0002', 'assistant_not_found', 'another account cannot select an active assistant it does not own');
select throws_ok($$select atum.desktop_write_account_preferences('12400000-0000-4000-8000-000000000001',1,'{"schema_version":1,"chat_pins":["12400000-0000-4000-8000-0000000000c2"]}'::jsonb)$$, 'P0002', 'conversation_not_found', 'another account cannot pin a conversation it does not own');
select throws_ok($$select atum.desktop_write_account_preferences('12400000-0000-4000-8000-000000000099',0,'{"schema_version":1}'::jsonb)$$, 'P0002', 'account_not_found', 'the immutable target account must exist');

insert into atum.conversation_participants(conversation_id,participant_type,user_id)
values ('12400000-0000-4000-8000-0000000000c2','user','12400000-0000-4000-8000-000000000001');
select lives_ok($$select atum.desktop_write_account_preferences('12400000-0000-4000-8000-000000000001',1,'{"schema_version":1,"chat_pins":["12400000-0000-4000-8000-0000000000c2"]}'::jsonb)$$,'a member can pin a conversation owned by someone else');
delete from atum.conversation_participants where conversation_id='12400000-0000-4000-8000-0000000000c2';
select lives_ok($$select atum.desktop_write_account_preferences('12400000-0000-4000-8000-000000000001',2,'{"schema_version":1,"app":{"language":"en"},"chat_pins":["12400000-0000-4000-8000-0000000000c2"]}'::jsonb)$$,'a retained inaccessible pin never blocks an unrelated preference update');
select ok(atum_private.valid_account_preferences('{"schema_version":1,"app":{"text_size_percent":516}}'::jsonb),'portable text size accepts the existing native zoom range');
select * from finish();
rollback;
