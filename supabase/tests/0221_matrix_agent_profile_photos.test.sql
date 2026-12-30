-- 0221 canonical principal-owned agent photos.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql

select set_config('p.main_assistant',(select id::text from atum.assistants
  where owner_principal=current_setting('f.owner')::uuid and principal=current_setting('f.agent')::uuid),true);

create temporary table avatar_sibling_begin as select atum.matrix_agent_create_begin(
  current_setting('f.owner')::uuid,'12200000-0000-4000-8000-000000000001','Avatar sibling') r;
create temporary table avatar_sibling_finish as select atum.matrix_agent_create_finish(
  current_setting('f.owner')::uuid,'12200000-0000-4000-8000-000000000001',
  'https://authority.test/','avatar-sibling','@'||(r->>'username')||':authority.test') r from avatar_sibling_begin;
select set_config('p.sibling',(select r->'agent'->>'principal' from avatar_sibling_finish),true);
select set_config('p.sibling_assistant',(select id::text from atum.assistants
  where owner_principal=current_setting('f.owner')::uuid and principal=current_setting('p.sibling')::uuid),true);

select has_column('atum','assistant_avatar_uploads','owner_principal',
  'the existing assistant photo ledger supports principal-owned agents');
select col_is_null('atum','assistant_avatar_uploads','owner_user_id',
  'legacy user ownership is nullable only because exactly one owner kind is required');
select has_function('atum','matrix_reserve_agent_avatar_upload',array['uuid','uuid','uuid','text'],
  'principal-owned avatar reservation exists');
select has_function('atum','matrix_complete_agent_avatar_upload',
  array['uuid','uuid','uuid','uuid','text','text','bigint'],'principal-owned avatar completion exists');
select has_function('atum','matrix_clear_agent_avatar',array['uuid','uuid','uuid'],
  'principal-owned avatar removal exists');
select ok(has_function_privilege('service_role','atum.matrix_reserve_agent_avatar_upload(uuid,uuid,uuid,text)','EXECUTE')
  and not has_function_privilege('authenticated','atum.matrix_reserve_agent_avatar_upload(uuid,uuid,uuid,text)','EXECUTE'),
  'only the service role may reserve a principal-owned photo');
select ok(not has_function_privilege('service_role',
  'atum_private.matrix_agent_avatar_target(uuid,uuid,uuid,boolean)','EXECUTE'),
  'the origin/Main helper remains private');

create temporary table self_photo as select atum.matrix_reserve_agent_avatar_upload(
  current_setting('f.owner')::uuid,current_setting('p.sibling')::uuid,
  current_setting('p.sibling')::uuid,'image/png') r;
select is((select r->>'contentType' from self_photo),'image/png',
  'an ordinary active agent may reserve its own photo');
select ok((select r->>'storagePath' from self_photo) ~
  ('^assistants/principals/'||current_setting('f.owner')||'/'||current_setting('p.sibling_assistant')||'/[0-9a-f-]+[.]png$'),
  'the immutable path is derived from canonical owner and assistant ids');
select ok((select owner_user_id is null and owner_principal=current_setting('f.owner')::uuid
  from atum.assistant_avatar_uploads where id=(select (r->>'uploadId')::uuid from self_photo)),
  'the shared ledger records exactly the principal owner');
select is((atum.matrix_complete_agent_avatar_upload(
  current_setting('f.owner')::uuid,current_setting('p.sibling')::uuid,current_setting('p.sibling')::uuid,
  (select (r->>'uploadId')::uuid from self_photo),
  'https://cdn.example.test/'||(select r->>'storagePath' from self_photo),'image/png',8)->>'avatarUrl'),
  'https://cdn.example.test/'||(select r->>'storagePath' from self_photo),
  'completion stores the server-derived canonical assistant URL');
select is((select avatar_url from atum.assistants where id=current_setting('p.sibling_assistant')::uuid),
  'https://cdn.example.test/'||(select r->>'storagePath' from self_photo),
  'the existing assistant row is the source of truth');

select throws_ok(format($q$select atum.matrix_clear_agent_avatar(%L::uuid,%L::uuid,%L::uuid)$q$,
  current_setting('f.owner'),current_setting('p.sibling'),current_setting('f.agent')),
  'P0001','matrix_denied','an ordinary agent cannot edit Main');

create temporary table main_photo as select atum.matrix_reserve_agent_avatar_upload(
  current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  current_setting('p.sibling')::uuid,'image/webp') r;
select is((atum.matrix_complete_agent_avatar_upload(
  current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,current_setting('p.sibling')::uuid,
  (select (r->>'uploadId')::uuid from main_photo),
  'https://cdn.example.test/'||(select r->>'storagePath' from main_photo),'image/webp',12)->>'avatarUrl'),
  'https://cdn.example.test/'||(select r->>'storagePath' from main_photo),
  'current Main may change an active sibling photo');
select is((atum.matrix_clear_agent_avatar(
  current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,current_setting('p.sibling')::uuid)->>'avatarUrl'),
  null::text,'Main may clear the same canonical sibling photo');
select is((atum.matrix_clear_agent_avatar(
  current_setting('f.owner')::uuid,null::uuid,current_setting('p.sibling')::uuid)->>'avatarUrl'),
  null::text,'the authenticated owner may clear an owned agent photo without impersonating Main');

create temporary table stale_photo as select atum.matrix_reserve_agent_avatar_upload(
  current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  current_setting('p.sibling')::uuid,'image/png') r;
select atum.matrix_clear_agent_avatar(
  current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,current_setting('p.sibling')::uuid);
select throws_ok(format($q$select atum.matrix_complete_agent_avatar_upload(
  %L::uuid,%L::uuid,%L::uuid,%L::uuid,%L,%L,8)$q$,
  current_setting('f.owner'),current_setting('f.agent'),current_setting('p.sibling'),
  (select r->>'uploadId' from stale_photo),
  'https://cdn.example.test/'||(select r->>'storagePath' from stale_photo),'image/png'),
  'PT409','matrix_conflict','a superseded avatar upload is a retryable revision conflict');

select set_config('p.other_owner',atum.matrix_resolve_principal('https://authority.test/',
  '01JDRVCMPNXQ7R8S9T0V2W3X4Z')->>'principal',true);
select throws_ok(format($q$select atum.matrix_reserve_agent_avatar_upload(%L::uuid,%L::uuid,%L::uuid,'image/png')$q$,
  current_setting('p.other_owner'),current_setting('f.agent'),current_setting('p.sibling')),
  'P0001','matrix_denied','a caller cannot rebind the owner');
select throws_ok(format($q$select atum.matrix_reserve_agent_avatar_upload(%L::uuid,%L::uuid,%L::uuid,'image/gif')$q$,
  current_setting('f.owner'),current_setting('f.agent'),current_setting('p.sibling')),
  'P0001','matrix_invalid','only the existing photo MIME allowlist is accepted');
select throws_ok(format($q$select atum.matrix_reserve_agent_avatar_upload(%L::uuid,%L::uuid,
  '12200000-0000-4000-8000-000000000099'::uuid,'image/png')$q$,
  current_setting('f.owner'),current_setting('f.agent')),
  'P0001','matrix_not_found','a missing target stays missing');

select * from finish();
rollback;
