begin;

create extension if not exists pgtap with schema extensions;
select plan(25);

select has_column('atum','handles','avatar_storage_path','avatar object path exists');
select has_column('atum','handles','avatar_url','avatar public url exists');
select has_table('atum','avatar_uploads','avatar upload reservations exist');
select ok(not has_table_privilege('authenticated','atum.avatar_uploads','SELECT'),
  'authenticated users cannot read avatar reservations');
select ok(not has_function_privilege('authenticated','atum.desktop_reserve_avatar_upload(uuid,text)','EXECUTE'),
  'authenticated users cannot reserve an avatar upload for a subject');
select ok(not has_function_privilege('authenticated','atum.desktop_complete_avatar_upload(uuid,uuid,text,text,bigint)','EXECUTE'),
  'authenticated users cannot complete an avatar upload for a subject');
select is(
  (select public::text || '|' || file_size_limit::text || '|' || array_to_string(allowed_mime_types, ',')
   from storage.buckets where id = 'atum-avatars-v1'),
  'true|2097152|image/jpeg,image/png,image/webp',
  'the avatar bucket is public-read with bounded size and image-only MIME types');

insert into auth.users(id,instance_id,aud,role,email,encrypted_password,email_confirmed_at,
  raw_app_meta_data,raw_user_meta_data,created_at,updated_at) values
('78000000-0000-4000-8000-000000000001','00000000-0000-0000-0000-000000000000','authenticated','authenticated','avatar-owner@example.test','',now(),'{}','{}',now(),now()),
('78000000-0000-4000-8000-000000000002','00000000-0000-0000-0000-000000000000','authenticated','authenticated','avatar-peer@example.test','',now(),'{}','{}',now(),now());
insert into atum.account_memberships(id,user_id,status,email_verified) values
('78000000-0000-4000-8000-000000000101','78000000-0000-4000-8000-000000000001','active',true),
('78000000-0000-4000-8000-000000000102','78000000-0000-4000-8000-000000000002','active',true);
insert into atum.handles(user_id,handle,display_name) values
('78000000-0000-4000-8000-000000000001','anh-sen-7801','Owner'),
('78000000-0000-4000-8000-000000000002','peer-7802','Peer');
insert into atum.contacts(owner_user_id, contact_user_id) values
('78000000-0000-4000-8000-000000000001','78000000-0000-4000-8000-000000000002'),
('78000000-0000-4000-8000-000000000002','78000000-0000-4000-8000-000000000001');

select throws_ok($$select atum.desktop_reserve_avatar_upload('78000000-0000-4000-8000-000000000001','image/gif')$$,
  '22023','upload_invalid','a reservation rejects an unsupported content type');
select throws_ok($$select atum.desktop_reserve_avatar_upload('78000000-0000-4000-8000-000000000099','image/png')$$,
  'P0002','identity_not_found','a reservation for an unknown subject fails closed');

create temporary table avatar_probe as
  select atum.desktop_reserve_avatar_upload('78000000-0000-4000-8000-000000000001','image/png') as reservation;
select ok((select (reservation->>'storage_path') like '78000000-0000-4000-8000-000000000001/%.png' from avatar_probe),
  'the object path is server-chosen under the subject and carries the type extension');
select is((select reservation->>'storage_bucket' from avatar_probe), 'atum-avatars-v1', 'reservations target the avatar bucket');

select throws_ok(
  format($$select atum.desktop_complete_avatar_upload('78000000-0000-4000-8000-000000000002', %L, 'https://cdn.atum.test/a.png', 'image/png', 1024)$$,
    (select reservation->>'upload_id' from avatar_probe)),
  'P0002','not_found','another subject cannot complete the reservation');
select throws_ok(
  format($$select atum.desktop_complete_avatar_upload('78000000-0000-4000-8000-000000000001', %L, 'https://cdn.atum.test/a.png', 'image/jpeg', 1024)$$,
    (select reservation->>'upload_id' from avatar_probe)),
  '22023','upload_invalid','the observed type must match the reservation');
select throws_ok(
  format($$select atum.desktop_complete_avatar_upload('78000000-0000-4000-8000-000000000001', %L, 'https://cdn.atum.test/a.png', 'image/png', 2097153)$$,
    (select reservation->>'upload_id' from avatar_probe)),
  '22023','payload_too_large','an oversized object is rejected');
select throws_ok(
  format($$select atum.desktop_complete_avatar_upload('78000000-0000-4000-8000-000000000001', %L, 'http://cdn.atum.test/a.png', 'image/png', 1024)$$,
    (select reservation->>'upload_id' from avatar_probe)),
  '22023','upload_invalid','a non-https public url is rejected');

select is(
  (select r->'user'->>'avatar_url' from atum.desktop_complete_avatar_upload('78000000-0000-4000-8000-000000000001',
    (select (reservation->>'upload_id')::uuid from avatar_probe), 'https://cdn.atum.test/a.png', 'image/png', 1024) r),
  'https://cdn.atum.test/a.png', 'completion stores the public url and returns the identity');
select is((select avatar_storage_path from atum.handles where user_id='78000000-0000-4000-8000-000000000001'),
  (select reservation->>'storage_path' from avatar_probe), 'completion records the object path');
select throws_ok(
  format($$select atum.desktop_complete_avatar_upload('78000000-0000-4000-8000-000000000001', %L, 'https://cdn.atum.test/a.png', 'image/png', 1024)$$,
    (select reservation->>'upload_id' from avatar_probe)),
  '22023','upload_invalid','a reservation completes at most once');

select is(
  (select r->>'previous_storage_path' from atum.desktop_complete_avatar_upload('78000000-0000-4000-8000-000000000001',
    (select (atum.desktop_reserve_avatar_upload('78000000-0000-4000-8000-000000000001','image/webp')->>'upload_id')::uuid),
    'https://cdn.atum.test/b.webp', 'image/webp', 2048) r),
  (select reservation->>'storage_path' from avatar_probe), 'replacing the avatar returns the previous object path for cleanup');

select is(atum.desktop_identity_projection('78000000-0000-4000-8000-000000000001')->>'avatar_url',
  'https://cdn.atum.test/b.webp', 'the identity projection carries the current avatar');
select is(atum.social_projection('78000000-0000-4000-8000-000000000002','78000000-0000-4000-8000-000000000001')->'profile'->>'avatar',
  'https://cdn.atum.test/b.webp', 'a connected peer sees the avatar in the social profile');
select is(atum.social_projection('78000000-0000-4000-8000-000000000001','78000000-0000-4000-8000-000000000002')->'profile'->>'avatar',
  null, 'a peer without an avatar still projects null');

select is(
  (select r->>'previous_storage_path' from atum.desktop_clear_avatar('78000000-0000-4000-8000-000000000001') r),
  (select avatar_storage_path from atum.handles where user_id='78000000-0000-4000-8000-000000000001') , 'clearing returns the object path to remove');
select is(atum.desktop_identity_projection('78000000-0000-4000-8000-000000000001')->>'avatar_url', null,
  'clearing removes the avatar from the projection');

create temporary table expired_probe as
  select (atum.desktop_reserve_avatar_upload('78000000-0000-4000-8000-000000000001','image/png')->>'upload_id')::uuid as upload_id;
update atum.avatar_uploads set expires_at = now() - interval '1 minute'
  where id = (select upload_id from expired_probe);
select throws_ok(
  format($$select atum.desktop_complete_avatar_upload('78000000-0000-4000-8000-000000000001', %L, 'https://cdn.atum.test/c.png', 'image/png', 1024)$$,
    (select upload_id from expired_probe)),
  '22023','upload_invalid','an expired reservation cannot complete');

select * from finish();
rollback;
