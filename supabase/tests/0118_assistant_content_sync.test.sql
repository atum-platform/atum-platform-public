begin;
create extension if not exists pgtap with schema extensions;
select plan(35);

select has_table('atum_private', 'assistant_skill_bundles', 'skill bundles use a private ledger');
select has_table('atum_private', 'assistant_memory', 'assistant memory uses a private ledger');
select ok(not has_table_privilege('service_role', 'atum_private.assistant_skill_bundles', 'SELECT'),
  'service callers cannot read the skill ledger directly');
select ok(not has_table_privilege('service_role', 'atum_private.assistant_memory', 'SELECT'),
  'service callers cannot read private memory directly');
select ok(
  has_function_privilege('service_role', 'atum.desktop_reserve_assistant_skill_bundle(uuid,uuid,text,integer)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.desktop_read_assistant_skill_bundle(uuid,uuid,text)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.desktop_read_assistant_memory(uuid,uuid)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.desktop_write_assistant_memory(uuid,uuid,bigint,boolean,jsonb)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.desktop_reserve_assistant_skill_bundle(uuid,uuid,text,integer)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.desktop_read_assistant_skill_bundle(uuid,uuid,text)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.desktop_write_assistant_memory(uuid,uuid,bigint,boolean,jsonb)', 'EXECUTE'),
  'content RPCs are service-only');
select is((select public from storage.buckets where id = 'assistant-skills'), false,
  'assistant skill bucket is private');
select is((select file_size_limit from storage.buckets where id = 'assistant-skills'), 3145728::bigint,
  'assistant skill bucket caps uploads at three MiB');
select is((select allowed_mime_types from storage.buckets where id = 'assistant-skills'), array['application/json']::text[],
  'assistant skill bucket accepts only canonical JSON bundles');

select ok(not atum_private.valid_assistant_memory(jsonb_build_object('memory', jsonb_build_array(E'\tentry'), 'user', '[]'::jsonb)), 'reject leading tab');
select ok(not atum_private.valid_assistant_memory(jsonb_build_object('memory', jsonb_build_array(E'entry\n'), 'user', '[]'::jsonb)), 'reject trailing newline');
select ok(not atum_private.valid_assistant_memory(jsonb_build_object('memory', jsonb_build_array(chr(160) || 'entry'), 'user', '[]'::jsonb)), 'reject leading NBSP');
select ok(not atum_private.valid_assistant_memory(jsonb_build_object('memory', jsonb_build_array('entry' || chr(65279)), 'user', '[]'::jsonb)), 'reject trailing BOM');

insert into auth.users(id,instance_id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data,created_at,updated_at) values
('11800000-0000-4000-8000-000000000001','00000000-0000-0000-0000-000000000000','authenticated','authenticated','content-owner@example.test','',now(),'{}','{}',now(),now()),
('11800000-0000-4000-8000-000000000002','00000000-0000-0000-0000-000000000000','authenticated','authenticated','content-other@example.test','',now(),'{}','{}',now(),now()),
('11800000-0000-4000-8000-000000000003','00000000-0000-0000-0000-000000000000','authenticated','authenticated','content-quota@example.test','',now(),'{}','{}',now(),now());
insert into atum.handles(user_id,handle,display_name,assistant_name,assistant_naming_state) values
('11800000-0000-4000-8000-000000000001','content-owner','Owner','Helper','done'),
('11800000-0000-4000-8000-000000000002','content-other','Other','Helper','done'),
('11800000-0000-4000-8000-000000000003','content-quota','Quota','Helper','done');
insert into atum.assistants(id,owner_user_id,identity_id,display_name,avatar,is_default,lifecycle_revision,status) values
('11800000-0000-4000-8000-0000000000a1','11800000-0000-4000-8000-000000000001','11800000-0000-4000-8000-000000000011','Writer','✍️',false,1,'active'),
('11800000-0000-4000-8000-0000000000a2','11800000-0000-4000-8000-000000000001','11800000-0000-4000-8000-000000000012','Retired','🪦',false,2,'retired'),
('11800000-0000-4000-8000-0000000000a3','11800000-0000-4000-8000-000000000003','11800000-0000-4000-8000-000000000013','Quota','📦',false,1,'active');

select throws_ok($$select atum.desktop_reserve_assistant_skill_bundle('11800000-0000-4000-8000-000000000002','11800000-0000-4000-8000-0000000000a1',repeat('a',64),12)$$,
  'P0002','assistant_not_found','another owner cannot reserve an assistant skill bundle');
select throws_ok($$select atum.desktop_reserve_assistant_skill_bundle('11800000-0000-4000-8000-000000000001','11800000-0000-4000-8000-0000000000a2',repeat('a',64),12)$$,
  'P0002','assistant_not_found','a retired assistant cannot reserve an assistant skill bundle');
select is((atum.desktop_reserve_assistant_skill_bundle('11800000-0000-4000-8000-000000000001','11800000-0000-4000-8000-0000000000a1',repeat('a',64),12))->>'storage_path',
  '11800000-0000-4000-8000-000000000001/' || repeat('a',64) || '.json', 'the reservation derives an owner-scoped immutable storage path');
select is((atum.desktop_reserve_assistant_skill_bundle('11800000-0000-4000-8000-000000000001','11800000-0000-4000-8000-0000000000a1',repeat('a',64),12))->>'storage_path',
  '11800000-0000-4000-8000-000000000001/' || repeat('a',64) || '.json', 'a lost-response retry returns the same immutable reservation');
select is((select count(*) from atum_private.assistant_skill_bundles where owner_user_id='11800000-0000-4000-8000-000000000001' and sha256=repeat('a',64)), 1::bigint,
  'a retry does not duplicate the private skill ledger row');
select throws_ok($$select atum.desktop_reserve_assistant_skill_bundle('11800000-0000-4000-8000-000000000001','11800000-0000-4000-8000-0000000000a1',repeat('a',64),13)$$,
  '22023','invalid_bundle','a hash cannot be replayed with different canonical bytes');

insert into atum_private.assistant_skill_bundles(owner_user_id,sha256,byte_size)
select '11800000-0000-4000-8000-000000000003', lpad(to_hex(value),64,'0'), 3145728 from generate_series(1,42) as value;
select throws_ok($$select atum.desktop_reserve_assistant_skill_bundle('11800000-0000-4000-8000-000000000003','11800000-0000-4000-8000-0000000000a3',repeat('f',64),2097153)$$,
  '54000','payload_too_large','the per-owner immutable bundle quota is enforced');
select throws_ok($$select atum.desktop_read_assistant_skill_bundle('11800000-0000-4000-8000-000000000002','11800000-0000-4000-8000-0000000000a1',repeat('a',64))$$,
  'P0002','assistant_not_found','another owner cannot read an assistant skill bundle');
select is((atum.desktop_read_assistant_skill_bundle('11800000-0000-4000-8000-000000000001','11800000-0000-4000-8000-0000000000a1',repeat('a',64)))->>'storage_path',
  '11800000-0000-4000-8000-000000000001/' || repeat('a',64) || '.json', 'skill reads derive the same server-owned storage path');

select is((atum.desktop_read_assistant_memory('11800000-0000-4000-8000-000000000001','11800000-0000-4000-8000-0000000000a1'))->>'revision', '0', 'memory starts at revision zero');
select is((atum.desktop_read_assistant_memory('11800000-0000-4000-8000-000000000001','11800000-0000-4000-8000-0000000000a1'))->>'enabled', 'false', 'memory sync starts disabled');
select is((atum.desktop_read_assistant_memory('11800000-0000-4000-8000-000000000001','11800000-0000-4000-8000-0000000000a1'))->'snapshot', '{"memory":[],"user":[]}'::jsonb,
  'memory starts with an empty allowlisted snapshot');
select ok(atum_private.valid_assistant_memory('{"memory":["remember"],"user":["Nguyễn"]}'::jsonb), 'memory accepts bounded string arrays');
select ok(not atum_private.valid_assistant_memory('{"memory":[],"user":[],"owner_user_id":"forged"}'::jsonb), 'memory rejects authority-bearing extra fields');
select ok(not atum_private.valid_assistant_memory(jsonb_build_object('memory',(select jsonb_agg('x'::text) from generate_series(1,513)), 'user','[]'::jsonb)),
  'memory rejects arrays longer than 512 entries');
select ok(not atum_private.valid_assistant_memory('{"memory":[1],"user":[]}'::jsonb), 'memory rejects non-string array entries');

create temporary table saved_memory as select atum.desktop_write_assistant_memory(
  '11800000-0000-4000-8000-000000000001','11800000-0000-4000-8000-0000000000a1',0,true,'{"memory":["remember"],"user":["Nguyễn"]}'::jsonb) as result;
select is((select result->>'revision' from saved_memory), '1', 'the first memory write advances its revision');
select is((select result->>'enabled' from saved_memory), 'true', 'the memory write records its enabled state');
select is((select result->'snapshot' from saved_memory), '{"memory":["remember"],"user":["Nguyễn"]}'::jsonb, 'the memory write preserves its validated snapshot');
select throws_ok($$select atum.desktop_write_assistant_memory('11800000-0000-4000-8000-000000000001','11800000-0000-4000-8000-0000000000a1',0,false,'{"memory":[],"user":[]}'::jsonb)$$,
  'PT409','revision_conflict','a stale memory write cannot overwrite the current revision');
select is(atum.desktop_read_assistant_memory('11800000-0000-4000-8000-000000000001','11800000-0000-4000-8000-0000000000a1'),
  (select result from saved_memory), 'stale conflict preserves the complete accepted memory state');
select throws_ok($$select atum.desktop_read_assistant_memory('11800000-0000-4000-8000-000000000002','11800000-0000-4000-8000-0000000000a1')$$,
  'P0002','assistant_not_found','another owner cannot read private memory');
select throws_ok($$select atum.desktop_read_assistant_memory('11800000-0000-4000-8000-000000000001','11800000-0000-4000-8000-0000000000a2')$$,
  'P0002','assistant_not_found','retired assistants cannot read private memory');

select * from finish();
rollback;
