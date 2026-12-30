begin;

create extension if not exists pgtap with schema extensions;
select plan(19);

select has_column('atum','handles','last_handle_change_at','handle cooldown timestamp exists');
select has_column('atum','handles','handle_customized','first customization state exists');
select has_table('atum','reserved_handles','reserved handles are table-driven');
select has_table('atum','handle_change_events','append-only handle audit exists');
select has_function('atum','rename_handle',array['text'],'rename RPC exists');
select ok(has_function_privilege('authenticated','atum.rename_handle(text)','EXECUTE'),
  'authenticated users can invoke rename RPC');
select ok(not has_table_privilege('authenticated','atum.reserved_handles','INSERT'),
  'authenticated users cannot extend reserved handles');
select ok(not has_table_privilege('authenticated','atum.handle_change_events','INSERT'),
  'authenticated users cannot forge audit rows');

insert into auth.users(id,instance_id,aud,role,email,encrypted_password,email_confirmed_at,
  raw_app_meta_data,raw_user_meta_data,created_at,updated_at) values
('69000000-0000-4000-8000-000000000001','00000000-0000-0000-0000-000000000000','authenticated','authenticated','rename-owner@example.test','',now(),'{}','{}',now(),now()),
('69000000-0000-4000-8000-000000000002','00000000-0000-0000-0000-000000000000','authenticated','authenticated','rename-other@example.test','',now(),'{}','{}',now(),now());
insert into atum.handles(user_id,handle,display_name) values
('69000000-0000-4000-8000-000000000001','bright-river-1001','Owner'),
('69000000-0000-4000-8000-000000000002','taken-name','Other');

set local role authenticated;
select set_config('request.jwt.claim.sub','69000000-0000-4000-8000-000000000001',true);
select throws_ok($$select atum.rename_handle('Bad_Name')$$,'22023','invalid','format is enforced');
select throws_ok($$select atum.rename_handle('admin')$$,'22023','reserved','reserved names are rejected');
select throws_ok($$select atum.rename_handle('taken-name')$$,'23505','taken','existing handles are rejected');
select is(atum.rename_handle('owner-custom'),'owner-custom','first custom claim bypasses cooldown');
select is((select handle from atum.handles where user_id='69000000-0000-4000-8000-000000000001'),
  'owner-custom','RPC changes the live handle');
select ok((select handle_customized and last_handle_change_at is not null from atum.handles
  where user_id='69000000-0000-4000-8000-000000000001'),'first claim starts cooldown state');
reset role;
select is((select count(*)::integer from atum.handle_change_events
  where subject_id='69000000-0000-4000-8000-000000000001' and old_handle='bright-river-1001'
    and new_handle='owner-custom'),1,'successful rename appends one audit row');
set local role authenticated;
select set_config('request.jwt.claim.sub','69000000-0000-4000-8000-000000000001',true);
select throws_ok($$select atum.rename_handle('owner-second')$$,'55000','cooldown','repeat rename observes cooldown');
select throws_ok($$update atum.handles set handle='client-write' where user_id='69000000-0000-4000-8000-000000000001'$$,
  '42501','permission denied for table handles','handles remain select-only for authenticated users');
select throws_ok($$insert into atum.handle_change_events(subject_id,old_handle,new_handle)
  values('69000000-0000-4000-8000-000000000001','owner-custom','forged')$$,
  '42501','permission denied for table handle_change_events','audit is append-only from the client boundary');

reset role;
update atum.handles set last_handle_change_at=now()-interval '31 days'
  where user_id='69000000-0000-4000-8000-000000000001';
set local role authenticated;
select set_config('request.jwt.claim.sub','69000000-0000-4000-8000-000000000001',true);
select is(atum.rename_handle('owner-second'),'owner-second','rename succeeds after 30 days');

select * from finish();
rollback;
