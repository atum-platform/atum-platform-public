begin;
create extension if not exists pgtap with schema extensions;
select plan(55);

-- The photo authority stays service-only.  The public assistant table is a
-- read projection; reservations are a separate server-owned ledger.
select has_table('atum','assistant_avatar_uploads','assistant photo reservations have their own ledger');
select has_column('atum','assistants','avatar_url','assistants retain a server-derived photo URL');
select has_column('atum','assistants','avatar_revision','photo replacement has an authority revision');
select has_column('atum','addressed_turn_jobs','avatar_url','addressed jobs snapshot the photo URL');
select has_function('atum','desktop_reserve_assistant_avatar_upload',array['uuid','uuid','text'],'assistant photo reservation RPC exists');
select has_function('atum','desktop_complete_assistant_avatar_upload',array['uuid','uuid','uuid','text','text','bigint'],'assistant photo completion RPC exists');
select has_function('atum','desktop_clear_assistant_avatar',array['uuid','uuid'],'assistant photo removal RPC exists');
select ok(has_function_privilege('service_role','atum.desktop_reserve_assistant_avatar_upload(uuid,uuid,text)','EXECUTE'),
  'service role may reserve an assistant photo');
select ok(has_function_privilege('service_role','atum.desktop_complete_assistant_avatar_upload(uuid,uuid,uuid,text,text,bigint)','EXECUTE'),
  'service role may complete an assistant photo');
select ok(has_function_privilege('service_role','atum.desktop_clear_assistant_avatar(uuid,uuid)','EXECUTE'),
  'service role may clear an assistant photo');
select ok(not has_function_privilege('authenticated','atum.desktop_reserve_assistant_avatar_upload(uuid,uuid,text)','EXECUTE'),
  'clients cannot reserve a photo for an arbitrary assistant');
select ok(not has_function_privilege('authenticated','atum.desktop_complete_assistant_avatar_upload(uuid,uuid,uuid,text,text,bigint)','EXECUTE'),
  'clients cannot complete a photo for an arbitrary assistant');
select ok(not has_function_privilege('authenticated','atum.desktop_clear_assistant_avatar(uuid,uuid)','EXECUTE'),
  'clients cannot remove a photo for an arbitrary assistant');
select ok(not has_table_privilege('authenticated','atum.assistant_avatar_uploads','SELECT'),
  'clients cannot inspect photo reservations');
select ok(not has_table_privilege('authenticated','atum.assistant_avatar_uploads','INSERT'),
  'clients cannot forge photo reservations');
select ok(has_table_privilege('service_role','atum.assistant_avatar_uploads','SELECT'),
  'service role can inspect reservations for signed-upload completion');
select ok(has_table_privilege('service_role','atum.assistant_avatar_uploads','INSERT'),
  'service role can create reservations on behalf of the verified actor');

insert into auth.users(id,instance_id,aud,role,email,encrypted_password,email_confirmed_at,
  raw_app_meta_data,raw_user_meta_data,created_at,updated_at) values
('94000000-0000-4000-8000-000000000001','00000000-0000-0000-0000-000000000000','authenticated','authenticated','profile-owner@example.test','',now(),'{}','{}',now(),now()),
('94000000-0000-4000-8000-000000000002','00000000-0000-0000-0000-000000000000','authenticated','authenticated','profile-peer@example.test','',now(),'{}','{}',now(),now()),
('94000000-0000-4000-8000-000000000003','00000000-0000-0000-0000-000000000000','authenticated','authenticated','profile-other@example.test','',now(),'{}','{}',now(),now());
insert into atum.handles(user_id,handle,display_name,assistant_name,assistant_naming_state) values
('94000000-0000-4000-8000-000000000001','profile-owner','Owner','Default','done'),
('94000000-0000-4000-8000-000000000002','profile-peer','Peer',null,'unprompted'),
('94000000-0000-4000-8000-000000000003','profile-other','Other','Other','done');
insert into atum.account_memberships(user_id,status,email_verified) values
('94000000-0000-4000-8000-000000000001','active',true),
('94000000-0000-4000-8000-000000000002','active',true),
('94000000-0000-4000-8000-000000000003','active',true);
insert into atum.contacts(owner_user_id,contact_user_id) values
('94000000-0000-4000-8000-000000000001','94000000-0000-4000-8000-000000000002');
insert into atum.conversations(id,user_id) values
('94000000-0000-4000-8000-000000000010','94000000-0000-4000-8000-000000000001');
insert into atum.conversation_participants(conversation_id,participant_type,user_id) values
('94000000-0000-4000-8000-000000000010','user','94000000-0000-4000-8000-000000000001'),
('94000000-0000-4000-8000-000000000010','user','94000000-0000-4000-8000-000000000002');
insert into atum.assistants(id,owner_user_id,identity_id,display_name,avatar,is_default,lifecycle_revision) values
('94000000-0000-4000-8000-0000000000a1','94000000-0000-4000-8000-000000000001','94000000-0000-4000-8000-000000000101','Default','D',true,1),
('94000000-0000-4000-8000-0000000000a2','94000000-0000-4000-8000-000000000001','94000000-0000-4000-8000-000000000102','Named','N',false,1),
('94000000-0000-4000-8000-0000000000a3','94000000-0000-4000-8000-000000000003','94000000-0000-4000-8000-000000000103','Retired','R',false,1);
update atum.assistants set status='retired',lifecycle_revision=2 where id='94000000-0000-4000-8000-0000000000a3';

select throws_ok($$select atum.desktop_reserve_assistant_avatar_upload(null,'94000000-0000-4000-8000-0000000000a1','image/png')$$,
  '42501','forbidden','a null actor cannot reserve a photo');
select throws_ok($$select atum.desktop_reserve_assistant_avatar_upload('94000000-0000-4000-8000-000000000003','94000000-0000-4000-8000-0000000000a1','image/png')$$,
  'P0002','not_found','another owner cannot reserve this assistant photo');
select throws_ok($$select atum.desktop_reserve_assistant_avatar_upload('94000000-0000-4000-8000-000000000001','94000000-0000-4000-8000-0000000000a3','image/png')$$,
  'P0002','not_found','a retired assistant cannot reserve a photo');
select throws_ok($$select atum.desktop_reserve_assistant_avatar_upload('94000000-0000-4000-8000-000000000001','94000000-0000-4000-8000-0000000000a1','image/gif')$$,
  '22023','upload_invalid','only JPEG PNG and WebP can be reserved');

create temporary table first_photo(reservation jsonb);
insert into first_photo select atum.desktop_reserve_assistant_avatar_upload(
  '94000000-0000-4000-8000-000000000001','94000000-0000-4000-8000-0000000000a1','image/png');
select is((select reservation->>'content_type' from first_photo),'image/png','reservation records the requested MIME type');
select ok((select reservation->>'storage_path' from first_photo) ~ '^assistants/94000000-0000-4000-8000-000000000001/94000000-0000-4000-8000-0000000000a1/.+[.]png$',
  'reservation storage path is scoped to the owner, assistant, and MIME extension');
select throws_ok(format($$select atum.desktop_complete_assistant_avatar_upload('94000000-0000-4000-8000-000000000001','94000000-0000-4000-8000-0000000000a2',%L,'https://cdn.example.test/%s','image/png',100)$$,
  (select reservation->>'upload_id' from first_photo),(select reservation->>'storage_path' from first_photo)),
  'P0002','not_found','a reservation cannot complete against a sibling assistant');
select throws_ok(format($$select atum.desktop_complete_assistant_avatar_upload('94000000-0000-4000-8000-000000000003','94000000-0000-4000-8000-0000000000a1',%L,'https://cdn.example.test/%s','image/png',100)$$,
  (select reservation->>'upload_id' from first_photo),(select reservation->>'storage_path' from first_photo)),
  'P0002','not_found','another owner cannot complete a reservation');
select throws_ok(format($$select atum.desktop_complete_assistant_avatar_upload(null,'94000000-0000-4000-8000-0000000000a1',%L,'https://cdn.example.test/%s','image/png',100)$$,
  (select reservation->>'upload_id' from first_photo),(select reservation->>'storage_path' from first_photo)),
  '42501','forbidden','a null actor cannot complete a reservation');
select throws_ok(format($$select atum.desktop_complete_assistant_avatar_upload('94000000-0000-4000-8000-000000000001','94000000-0000-4000-8000-0000000000a1',%L,'https://cdn.example.test/%s','image/jpeg',100)$$,
  (select reservation->>'upload_id' from first_photo),(select reservation->>'storage_path' from first_photo)),
  '22023','upload_invalid','completion rechecks the observed MIME type');
select throws_ok(format($$select atum.desktop_complete_assistant_avatar_upload('94000000-0000-4000-8000-000000000001','94000000-0000-4000-8000-0000000000a1',%L,'https://cdn.example.test/%s','image/png',2097153)$$,
  (select reservation->>'upload_id' from first_photo),(select reservation->>'storage_path' from first_photo)),
  '22023','payload_too_large','completion rejects a photo over two MiB');
select is((atum.desktop_complete_assistant_avatar_upload('94000000-0000-4000-8000-000000000001',
  '94000000-0000-4000-8000-0000000000a1',(select (reservation->>'upload_id')::uuid from first_photo),
  'https://cdn.example.test/'||(select reservation->>'storage_path' from first_photo),'image/png',100)->'assistant'->>'avatar_url'),
  'https://cdn.example.test/'||(select reservation->>'storage_path' from first_photo),'a valid completion stores its server-derived URL');
select is((atum.desktop_complete_assistant_avatar_upload('94000000-0000-4000-8000-000000000001',
  '94000000-0000-4000-8000-0000000000a1',(select (reservation->>'upload_id')::uuid from first_photo),
  'https://cdn.example.test/'||(select reservation->>'storage_path' from first_photo),'image/png',100)->'assistant'->>'avatar_url'),
  'https://cdn.example.test/'||(select reservation->>'storage_path' from first_photo),'the current completed reservation is idempotent');
select throws_ok($$select atum.desktop_clear_assistant_avatar(null,'94000000-0000-4000-8000-0000000000a1')$$,
  '42501','forbidden','a null actor cannot clear a photo');
select throws_ok($$select atum.desktop_clear_assistant_avatar('94000000-0000-4000-8000-000000000003','94000000-0000-4000-8000-0000000000a1')$$,
  'P0002','not_found','another owner cannot clear a photo');
create temporary table retired_completion(reservation jsonb);
insert into retired_completion select atum.desktop_reserve_assistant_avatar_upload(
  '94000000-0000-4000-8000-000000000001','94000000-0000-4000-8000-0000000000a2','image/jpeg');
update atum.assistants set status='retired',lifecycle_revision=2 where id='94000000-0000-4000-8000-0000000000a2';
select throws_ok(format($$select atum.desktop_complete_assistant_avatar_upload('94000000-0000-4000-8000-000000000001','94000000-0000-4000-8000-0000000000a2',%L,'https://cdn.example.test/%s','image/jpeg',100)$$,
  (select reservation->>'upload_id' from retired_completion),(select reservation->>'storage_path' from retired_completion)),
  'P0002','not_found','retirement fences a previously reserved photo completion');
select throws_ok($$select atum.desktop_clear_assistant_avatar('94000000-0000-4000-8000-000000000001','94000000-0000-4000-8000-0000000000a2')$$,
  'P0002','not_found','retirement also fences photo removal');

-- A profile change after enqueue is deliberately not a message rewrite.
select is((atum.desktop_enqueue_addressed_message('94000000-0000-4000-8000-000000000001',
  '94000000-0000-4000-8000-000000000010','94000000-0000-4000-8000-000000000020','@Default old','en',
  '{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"assistant","id":"94000000-0000-4000-8000-0000000000a1"},"revision":1,"start_offset":0,"end_offset":8}]}'::jsonb,null)->>'replayed')::boolean,
  false,'DM enqueue captures the current assistant photo');
select is((select avatar_url from atum.addressed_turn_jobs where source_message_id='94000000-0000-4000-8000-000000000020'),
  'https://cdn.example.test/'||(select reservation->>'storage_path' from first_photo),'DM job retains the old photo URL');

create temporary table second_photo(reservation jsonb);
insert into second_photo select atum.desktop_reserve_assistant_avatar_upload(
  '94000000-0000-4000-8000-000000000001','94000000-0000-4000-8000-0000000000a1','image/webp');
select throws_ok(format($$select atum.desktop_complete_assistant_avatar_upload('94000000-0000-4000-8000-000000000001','94000000-0000-4000-8000-0000000000a1',%L,'https://cdn.example.test/%s','image/png',100)$$,
  (select reservation->>'upload_id' from first_photo),(select reservation->>'storage_path' from first_photo)),
  'PT409','version_conflict','an old completion cannot overwrite a newer reservation');
select is((atum.desktop_complete_assistant_avatar_upload('94000000-0000-4000-8000-000000000001',
  '94000000-0000-4000-8000-0000000000a1',(select (reservation->>'upload_id')::uuid from second_photo),
  'https://cdn.example.test/'||(select reservation->>'storage_path' from second_photo),'image/webp',200)->'assistant'->>'avatar_url'),
  'https://cdn.example.test/'||(select reservation->>'storage_path' from second_photo),'the newest reservation may complete');
select is((select avatar_url from atum.addressed_turn_jobs where source_message_id='94000000-0000-4000-8000-000000000020'),
  'https://cdn.example.test/'||(select reservation->>'storage_path' from first_photo),'new photos leave old DM jobs immutable');

-- Name registration remains on the lifecycle lane; it cannot consume or erase a photo.
select is((atum.desktop_register_assistant('94000000-0000-4000-8000-000000000001','94000000-0000-4000-8000-000000000101',
  'Default renamed','D',true,2)->'assistant'->>'avatar_url'),
  'https://cdn.example.test/'||(select reservation->>'storage_path' from second_photo),'default registration retains its photo');
select is((select avatar_revision from atum.assistants where id='94000000-0000-4000-8000-0000000000a1'),2::bigint,
  'a local lifecycle registration does not change the photo revision');
select is((select assistant_name from atum.handles where user_id='94000000-0000-4000-8000-000000000001'),'Default renamed',
  'default name registration keeps the legacy name mirror while retaining the photo');

-- Complete the old DM job after replacement and read it through the public
-- projection, where it must still carry the enqueue-time photo.
update atum.addressed_turn_jobs set status='dead_lettered',lease_token=null,lease_expires_at=null,last_error_code='test_cleanup'
  where status in ('pending','processing') and source_message_id<>'94000000-0000-4000-8000-000000000020';
select is((select count(*)::integer from atum.claim_addressed_turn_jobs('94000000-0000-4000-8000-000000000001',1,30)),1,
  'the DM job can be claimed for immutable attribution');
select lives_ok(format($$select atum.persist_addressed_turn_reply(%L,%L,'94000000-0000-4000-8000-000000000021','old photo reply')$$,
  (select id from atum.addressed_turn_jobs where source_message_id='94000000-0000-4000-8000-000000000020'),
  (select lease_token from atum.addressed_turn_jobs where source_message_id='94000000-0000-4000-8000-000000000020')),
  'DM completion persists after a newer current profile photo');
select is((atum.desktop_message_page('94000000-0000-4000-8000-000000000002','94000000-0000-4000-8000-000000000010',null,null,20)
  #>> '{0,metadata,assistant_identity,avatar_url}'),
  'https://cdn.example.test/'||(select reservation->>'storage_path' from first_photo),'DM reply projection retains the old immutable photo');

-- A room path uses the same trigger and must preserve its own enqueue snapshot.
update atum_private.group_runtime_settings set creation_enabled=true,addressing_enabled=true;
create temporary table profile_room(result jsonb);
insert into profile_room select atum.create_group_conversation('94000000-0000-4000-8000-000000000001','Profile room',
  array['94000000-0000-4000-8000-000000000002'::uuid],gen_random_uuid());
create function pg_temp.profile_room_id() returns uuid language sql stable as $$
  select (result->>'conversation_id')::uuid from profile_room;
$$;
select is((atum.desktop_enqueue_room_addressed_message('94000000-0000-4000-8000-000000000001',pg_temp.profile_room_id(),
  '94000000-0000-4000-8000-000000000030','@Atum room','en',
  '{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"assistant","id":"94000000-0000-4000-8000-0000000000a1"},"revision":2,"start_offset":0,"end_offset":5}]}'::jsonb,null,null)->>'replayed')::boolean,
  false,'room enqueue captures the current assistant photo');
select is((select avatar_url from atum.addressed_turn_jobs where source_message_id='94000000-0000-4000-8000-000000000030'),
  'https://cdn.example.test/'||(select reservation->>'storage_path' from second_photo),'room job captures its own current photo');
create temporary table clear_probe(result jsonb);
insert into clear_probe select atum.desktop_reserve_assistant_avatar_upload(
  '94000000-0000-4000-8000-000000000001','94000000-0000-4000-8000-0000000000a1','image/jpeg');
select is((atum.desktop_clear_assistant_avatar('94000000-0000-4000-8000-000000000001','94000000-0000-4000-8000-0000000000a1')
  ->'assistant'->>'avatar_url'),null::text,'clearing removes the current profile photo');
select throws_ok(format($$select atum.desktop_complete_assistant_avatar_upload('94000000-0000-4000-8000-000000000001','94000000-0000-4000-8000-0000000000a1',%L,'https://cdn.example.test/%s','image/jpeg',100)$$,
  (select result->>'upload_id' from clear_probe),(select result->>'storage_path' from clear_probe)),
  'PT409','version_conflict','clearing fences an older reservation completion');
select is((select avatar_url from atum.addressed_turn_jobs where source_message_id='94000000-0000-4000-8000-000000000030'),
  'https://cdn.example.test/'||(select reservation->>'storage_path' from second_photo),'clearing does not rewrite the room job snapshot');
update atum.addressed_turn_jobs set status='dead_lettered',lease_token=null,lease_expires_at=null,last_error_code='test_cleanup'
  where status in ('pending','processing') and source_message_id<>'94000000-0000-4000-8000-000000000030';
select is((select count(*)::integer from atum.claim_addressed_turn_jobs('94000000-0000-4000-8000-000000000001',1,30)),1,
  'the room assistant job is claimed by its owner');
select lives_ok(format($$select atum.persist_addressed_turn_reply(%L,%L,'94000000-0000-4000-8000-000000000031','room photo reply')$$,
  (select id from atum.addressed_turn_jobs where source_message_id='94000000-0000-4000-8000-000000000030'),
  (select lease_token from atum.addressed_turn_jobs where source_message_id='94000000-0000-4000-8000-000000000030')),
  'room completion persists with its snapshot');
select is((atum.desktop_message_page('94000000-0000-4000-8000-000000000002',pg_temp.profile_room_id(),null,null,20)
  #>> '{0,metadata,assistant_identity,avatar_url}'),
  'https://cdn.example.test/'||(select reservation->>'storage_path' from second_photo),'room reply projection retains the old immutable photo');

select ok((select metadata ? 'target_dispatches' and not(metadata ? 'mention_dispatch') from atum.messages where id='94000000-0000-4000-8000-000000000030'),
  'photo projection preserves room target attribution without a legacy aggregate');

-- A legacy restore attempt cannot restore an identity or its authorized upload.
select atum.desktop_register_assistant('94000000-0000-4000-8000-000000000001','94000000-0000-4000-8000-000000000102','Named','',false,3);
select throws_ok(format($$select atum.desktop_complete_assistant_avatar_upload('94000000-0000-4000-8000-000000000001','94000000-0000-4000-8000-0000000000a2',%L,'https://cdn.example.test/%s','image/jpeg',100)$$,
  (select reservation->>'upload_id' from retired_completion),(select reservation->>'storage_path' from retired_completion)),
  'P0002','not_found','a rejected legacy restore cannot authorize an old photo reservation');

select * from finish();
rollback;
