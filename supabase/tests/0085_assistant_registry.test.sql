begin;
create extension if not exists pgtap with schema extensions;
select plan(40);

-- Shape and access
select has_table('atum','assistants','the assistant registry exists');
select col_is_null('atum','assistants','identity_id','a backfilled default may be unclaimed');
select has_function('atum','desktop_register_assistant',array['uuid','uuid','text','text','boolean','integer'],'registration exists');
select has_function('atum','desktop_retire_assistant',array['uuid','uuid','integer'],'retirement exists');
select has_function('atum','desktop_assistants_projection',array['uuid'],'projection exists');
select ok(has_function_privilege('service_role','atum.desktop_register_assistant(uuid,uuid,text,text,boolean,integer)','EXECUTE'),
  'service role can register on behalf of a verified actor');
select ok(not has_function_privilege('authenticated','atum.desktop_register_assistant(uuid,uuid,text,text,boolean,integer)','EXECUTE'),
  'clients cannot register for an arbitrary subject');
select ok(not has_function_privilege('authenticated','atum.desktop_retire_assistant(uuid,uuid,integer)','EXECUTE'),
  'clients cannot retire for an arbitrary subject');
select ok(not has_function_privilege('authenticated','atum.desktop_assistants_projection(uuid)','EXECUTE'),
  'the projection is not client-reachable');
select ok(has_table_privilege('authenticated','atum.assistants','SELECT'), 'owners may read');
select ok(not has_table_privilege('authenticated','atum.assistants','INSERT'), 'owners may not write directly');

insert into auth.users(id,instance_id,aud,role,email,encrypted_password,email_confirmed_at,
  raw_app_meta_data,raw_user_meta_data,created_at,updated_at) values
('85000000-0000-4000-8000-000000000001','00000000-0000-0000-0000-000000000000','authenticated','authenticated','reg-owner@example.test','',now(),'{}','{}',now(),now()),
('85000000-0000-4000-8000-000000000002','00000000-0000-0000-0000-000000000000','authenticated','authenticated','reg-other@example.test','',now(),'{}','{}',now(),now());
insert into atum.handles(user_id,handle,display_name,assistant_name,assistant_naming_state) values
('85000000-0000-4000-8000-000000000001','reg-owner-8501','Owner','Mai','done'),
('85000000-0000-4000-8000-000000000002','reg-other-8502','Other',null,'unprompted');

-- Backfill: a default row per handle, named as the Trợ lý was, unclaimed.
select is((select count(*) from atum.assistants where owner_user_id='85000000-0000-4000-8000-000000000001' and is_default), 0::bigint,
  'fixtures inserted after the migration are not backfilled retroactively — the backfill covered rows that existed');
-- Simulate the backfill for these fixtures exactly as the migration did.
insert into atum.assistants (owner_user_id, identity_id, display_name, is_default, lifecycle_revision)
select h.user_id, null, coalesce(nullif(btrim(h.assistant_name), ''), 'Trợ lý'), true, 1
from atum.handles h where h.user_id in ('85000000-0000-4000-8000-000000000001','85000000-0000-4000-8000-000000000002');
select is((select display_name from atum.assistants where owner_user_id='85000000-0000-4000-8000-000000000001' and is_default), 'Mai',
  'a named Trợ lý backfills under its name');
select is((select display_name from atum.assistants where owner_user_id='85000000-0000-4000-8000-000000000002' and is_default), 'Trợ lý',
  'an unnamed one backfills under the fallback');

-- First device claims the default.
select is(
  (atum.desktop_register_assistant('85000000-0000-4000-8000-000000000001','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','Mai','🙂',true,2))->>'outcome',
  'registered','the first device claims the unclaimed default');
select is((select identity_id from atum.assistants where owner_user_id='85000000-0000-4000-8000-000000000001' and is_default),
  'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'::uuid, 'the default now carries that device''s identity');
-- A second device with a different identity is told to adopt, and creates no second default.
select is(
  (atum.desktop_register_assistant('85000000-0000-4000-8000-000000000001','bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb','Mai','',true,1))->>'outcome',
  'adopt','a second machine must adopt the plane''s default identity');
select is((select count(*) from atum.assistants where owner_user_id='85000000-0000-4000-8000-000000000001' and is_default), 1::bigint,
  'still exactly one default');
select is(
  (atum.desktop_register_assistant('85000000-0000-4000-8000-000000000001','bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb','Mai','',true,1))->'assistant'->>'identity_id',
  'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','the adopt response carries the identity to adopt');

-- Revisions: a stale registration loses and the stored name stands.
select is(
  (atum.desktop_register_assistant('85000000-0000-4000-8000-000000000001','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','Older','',true,1))->>'outcome',
  'stale','a lower revision cannot overwrite a newer hosted name');
select is((select display_name from atum.assistants where owner_user_id='85000000-0000-4000-8000-000000000001' and is_default), 'Mai',
  'the stored name stands after a stale registration');
select is(
  (atum.desktop_register_assistant('85000000-0000-4000-8000-000000000001','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa','Mai Linh','',true,3))->>'outcome',
  'registered','a higher revision updates');

-- Mirror: the default's name and handles.assistant_name agree in both directions.
select is((select assistant_name from atum.handles where user_id='85000000-0000-4000-8000-000000000001'), 'Mai Linh',
  'renaming the default assistant renames the Trợ lý');
update atum.handles set assistant_name='Mai Anh' where user_id='85000000-0000-4000-8000-000000000001';
select is((select display_name from atum.assistants where owner_user_id='85000000-0000-4000-8000-000000000001' and is_default), 'Mai Anh',
  'the legacy naming write reaches the default assistant');
select is((select lifecycle_revision from atum.assistants where owner_user_id='85000000-0000-4000-8000-000000000001' and is_default), 4,
  'and bumps its revision');

-- Named agents: two of them, one owner; idempotent re-registration; retirement.
select is(
  (atum.desktop_register_assistant('85000000-0000-4000-8000-000000000001','cccccccc-cccc-4ccc-8ccc-cccccccccccc','Marketing','📣',false,1))->>'outcome',
  'registered','a named agent registers');
select is(
  (atum.desktop_register_assistant('85000000-0000-4000-8000-000000000001','dddddddd-dddd-4ddd-8ddd-dddddddddddd','Marketing','📣',false,1))->>'outcome',
  'registered','two agents may share a display name under distinct identities');
select is(
  (atum.desktop_register_assistant('85000000-0000-4000-8000-000000000001','cccccccc-cccc-4ccc-8ccc-cccccccccccc','Marketing','📣',false,1))->>'outcome',
  'stale','re-registering the same revision is a no-op');
select is(
  (atum.desktop_retire_assistant('85000000-0000-4000-8000-000000000001','cccccccc-cccc-4ccc-8ccc-cccccccccccc',2))->>'outcome',
  'retired','a named agent retires with a higher revision');
select throws_ok(
  $$select atum.desktop_retire_assistant('85000000-0000-4000-8000-000000000001','aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',9)$$,
  '22023','default_cannot_be_retired','the default assistant cannot be retired');
select throws_ok(
  $$select atum.desktop_register_assistant('85000000-0000-4000-8000-000000000001','eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee','moon','',false,1)$$,
  '22023','invalid','reserved names are refused at the registry too');
select is(jsonb_array_length(atum.desktop_assistants_projection('85000000-0000-4000-8000-000000000001')), 3,
  'the projection lists the default and both named agents, retired included');

-- A fallback is not a naming choice: do not consume the shell greeting.
select is((select assistant_name from atum.handles where user_id='85000000-0000-4000-8000-000000000002'), null::text,
  'the fallback leaves the unnamed handle untouched');
select is((select assistant_naming_state from atum.handles where user_id='85000000-0000-4000-8000-000000000002'), 'unprompted',
  'the fallback does not mark the naming greeting done');

insert into auth.users(id,instance_id,aud,role,email,encrypted_password,email_confirmed_at,
  raw_app_meta_data,raw_user_meta_data,created_at,updated_at) values
('85000000-0000-4000-8000-000000000003','00000000-0000-0000-0000-000000000000','authenticated','authenticated','reg-claim@example.test','',now(),'{}','{}',now(),now()),
('85000000-0000-4000-8000-000000000004','00000000-0000-0000-0000-000000000000','authenticated','authenticated','reg-new@example.test','',now(),'{}','{}',now(),now());
insert into atum.handles(user_id,handle,display_name,assistant_name,assistant_naming_state) values
('85000000-0000-4000-8000-000000000003','reg-claim-8503','Claim','Mai','done'),
('85000000-0000-4000-8000-000000000004','reg-new-8504','New','Linh','done');
insert into atum.assistants(
  owner_user_id,display_name,title,avatar,mark_shape,mark_color,is_default,lifecycle_revision)
values (
  '85000000-0000-4000-8000-000000000003','Mai','Người bạn','🙂','heart','coral',true,7);

select is(
  ((atum.desktop_register_assistant('85000000-0000-4000-8000-000000000003','eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee','Trợ lý','',true,1))->'assistant')
    - 'id' - 'is_default' - 'status' - 'avatar_url' - 'slug' - 'identity_revision' - 'definition_revision',
  '{"identity_id":"eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee","display_name":"Mai","title":"Người bạn","avatar":"🙂","mark_shape":"heart","mark_color":"coral","lifecycle_revision":7}'::jsonb,
  'claiming a default binds the identity without erasing newer hosted metadata');
select is((select assistant_name from atum.handles where user_id='85000000-0000-4000-8000-000000000003'), 'Mai',
  'a stale first claim preserves the mirrored name');
select is(
  (atum.desktop_register_assistant('85000000-0000-4000-8000-000000000003','eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee','Older','',true,2))->>'outcome',
  'stale','a claim must not regress the hosted revision and admit old writes');
select is(
  (atum.desktop_register_assistant('85000000-0000-4000-8000-000000000004','ffffffff-ffff-4fff-8fff-ffffffffffff','Trợ lý','',true,1))->'assistant'->>'display_name',
  'Linh','a post-migration account seeds its default from the existing handle name');

-- Retirement is permanent; legacy lifecycle counters cannot restore an identity.
select is(
  (atum.desktop_register_assistant('85000000-0000-4000-8000-000000000001','cccccccc-cccc-4ccc-8ccc-cccccccccccc','Marketing','📣',false,2))->'assistant'->>'status',
  'retired','replaying the retired revision cannot reactivate an agent');
select is(
  (atum.desktop_register_assistant('85000000-0000-4000-8000-000000000001','cccccccc-cccc-4ccc-8ccc-cccccccccccc','Marketing','📣',false,3))->'assistant'->>'status',
  'retired','a newer legacy revision cannot restore a retired identity');

select * from finish();
rollback;
