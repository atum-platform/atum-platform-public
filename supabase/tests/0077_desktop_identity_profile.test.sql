begin;

create extension if not exists pgtap with schema extensions;
select plan(28);

select has_column('atum','handles','display_name_customized','person-owned display name state exists');
select has_function('atum','desktop_identity_projection',array['uuid'],'desktop identity projection exists');
select has_function('atum','rename_handle_for',array['uuid','text'],'caller-explicit rename exists');
select has_function('atum','desktop_rename_handle',array['uuid','text'],'desktop rename exists');
select has_function('atum','desktop_update_display_name',array['uuid','text'],'desktop display-name update exists');
select ok(has_function_privilege('service_role','atum.desktop_rename_handle(uuid,text)','EXECUTE'),
  'service role can rename on behalf of a verified actor');
select ok(not has_function_privilege('authenticated','atum.desktop_rename_handle(uuid,text)','EXECUTE'),
  'authenticated users cannot rename an arbitrary subject');
select ok(not has_function_privilege('authenticated','atum.desktop_update_display_name(uuid,text)','EXECUTE'),
  'authenticated users cannot rename an arbitrary display name');
select ok(not has_function_privilege('authenticated','atum.rename_handle_for(uuid,text)','EXECUTE'),
  'the caller-explicit rename is not client-reachable');
select ok(not has_function_privilege('authenticated','atum.desktop_identity_projection(uuid)','EXECUTE'),
  'the projection is not client-reachable');
select ok(has_function_privilege('authenticated','atum.rename_handle(text)','EXECUTE'),
  'the 0069 authenticated rename keeps its grant');

insert into auth.users(id,instance_id,aud,role,email,encrypted_password,email_confirmed_at,
  raw_app_meta_data,raw_user_meta_data,created_at,updated_at) values
('77000000-0000-4000-8000-000000000001','00000000-0000-0000-0000-000000000000','authenticated','authenticated','profile-owner@example.test','',now(),'{}','{}',now(),now()),
('77000000-0000-4000-8000-000000000002','00000000-0000-0000-0000-000000000000','authenticated','authenticated','profile-other@example.test','',now(),'{}','{}',now(),now());
insert into atum.handles(user_id,handle,display_name) values
('77000000-0000-4000-8000-000000000001','an-sen-7701','Owner'),
('77000000-0000-4000-8000-000000000002','taken-seven','Other');

select is(
  atum.desktop_identity_projection('77000000-0000-4000-8000-000000000001'),
  jsonb_build_object('id','77000000-0000-4000-8000-000000000001','display_name','Owner','handle','an-sen-7701',
    'avatar_url',null,'handle_customized',false,'next_handle_change_at',null),
  'a fresh identity projects the placeholder with no customization and no cooldown');
select is(atum.desktop_identity_projection('77000000-0000-4000-8000-000000000099'), null,
  'an unknown subject projects nothing');

select throws_ok($$select atum.desktop_rename_handle('77000000-0000-4000-8000-000000000001','Bad_Name')$$,
  '22023','invalid','desktop rename enforces the format');
select throws_ok($$select atum.desktop_rename_handle('77000000-0000-4000-8000-000000000001','admin')$$,
  '22023','reserved','desktop rename rejects reserved names');
select throws_ok($$select atum.desktop_rename_handle('77000000-0000-4000-8000-000000000001','taken-seven')$$,
  '23505','taken','desktop rename rejects another person''s handle');
select throws_ok($$select atum.desktop_rename_handle('77000000-0000-4000-8000-000000000099','fresh-name')$$,
  'P0002','identity_not_found','desktop rename of an unknown subject fails closed');

select ok(
  (select (r->>'handle') = 'owner-chosen' and (r->>'handle_customized')::boolean
     and (r->>'next_handle_change_at') is not null
   from atum.desktop_rename_handle('77000000-0000-4000-8000-000000000001','owner-chosen') r),
  'the first custom claim succeeds, marks customization, and starts the cooldown window');
select is((select count(*)::integer from atum.handle_change_events
  where subject_id='77000000-0000-4000-8000-000000000001' and old_handle='an-sen-7701' and new_handle='owner-chosen'),
  1,'desktop rename appends the audit row');
select throws_ok($$select atum.desktop_rename_handle('77000000-0000-4000-8000-000000000001','owner-second')$$,
  '55000','cooldown','a second desktop rename observes the cooldown');
select is((select r->>'handle' from atum.desktop_rename_handle('77000000-0000-4000-8000-000000000001','owner-chosen') r),
  'owner-chosen','renaming to the current handle is a no-op success');

set local role authenticated;
select set_config('request.jwt.claim.sub','77000000-0000-4000-8000-000000000002',true);
select is(atum.rename_handle('other-chosen'),'other-chosen','the authenticated wrapper still renames its own caller');
reset role;
select is((select handle from atum.handles where user_id='77000000-0000-4000-8000-000000000002'),
  'other-chosen','the delegated wrapper wrote the live handle');

select throws_ok($$select atum.desktop_update_display_name('77000000-0000-4000-8000-000000000001','   ')$$,
  '22023','invalid','an empty display name is rejected');
select throws_ok($$select atum.desktop_update_display_name('77000000-0000-4000-8000-000000000001',repeat('a',81))$$,
  '22023','invalid','an 81-character display name is rejected');
select throws_ok($$select atum.desktop_update_display_name('77000000-0000-4000-8000-000000000001',E'Minh\x07')$$,
  '22023','invalid','control characters are rejected');
select is(
  (select r->>'display_name' from atum.desktop_update_display_name('77000000-0000-4000-8000-000000000001','  Nguyễn Minh  ') r),
  'Nguyễn Minh','a display name is trimmed and stored');
select ok((select display_name_customized from atum.handles where user_id='77000000-0000-4000-8000-000000000001'),
  'a person-set display name is marked customized');

select * from finish();
rollback;
