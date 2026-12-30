begin;

create extension if not exists pgtap with schema extensions;
select plan(25);

select has_function('atum', 'desktop_resource_refs_json', array['jsonb'],
  'the URL-free resource projection is a named seam');
select has_function('atum', 'resolve_desktop_artifact_ref', array['uuid','uuid','text','text'],
  'the conversation-scoped artifact resolver exists');
select ok((
  select procedure.prosecdef from pg_proc procedure
  join pg_namespace namespace on namespace.oid = procedure.pronamespace
  where namespace.nspname = 'atum' and procedure.proname = 'resolve_desktop_artifact_ref'
), 'the resolver has service-owned authority');
select ok((
  select procedure.proconfig @> array['search_path=""'] from pg_proc procedure
  join pg_namespace namespace on namespace.oid = procedure.pronamespace
  where namespace.nspname = 'atum' and procedure.proname = 'resolve_desktop_artifact_ref'
), 'the resolver pins an empty search path');
select ok(not has_function_privilege('authenticated',
  'atum.resolve_desktop_artifact_ref(uuid,uuid,text,text)', 'EXECUTE'),
  'browser users cannot call the resolver directly');
select ok(not has_function_privilege('anon',
  'atum.resolve_desktop_artifact_ref(uuid,uuid,text,text)', 'EXECUTE'),
  'anonymous users cannot call the resolver directly');
select ok(has_function_privilege('service_role',
  'atum.resolve_desktop_artifact_ref(uuid,uuid,text,text)', 'EXECUTE'),
  'the authenticated desktop server may resolve artifacts');

select is(
  atum.desktop_resource_refs_json('[{"kind":"artifact","resource_id":"moon.laso:42",
    "type":"document","title":"Lá số","status":"ready","presentation":{"intent":"open"}}]'::jsonb),
  '[{"kind":"artifact","resource_id":"moon.laso:42","type":"document",
    "title":"Lá số","status":"ready","presentation":{"intent":"open"}}]'::jsonb,
  'a canonical bounded reference is preserved exactly');
select is(atum.desktop_resource_refs_json('[]'::jsonb), '[]'::jsonb,
  'an empty resource list is valid but does not create an artifact surface');
select is(atum.desktop_resource_refs_json('[{"kind":"artifact","resource_id":"https://evil.test/x",
  "type":"document","title":"Leak","status":"ready"}]'::jsonb), null::jsonb,
  'URL-shaped resource ids fail closed');
select is(atum.desktop_resource_refs_json('[{"kind":"artifact","resource_id":"../secret",
  "type":"file","title":"Path","status":"ready"}]'::jsonb), null::jsonb,
  'path-shaped resource ids fail closed');
select is(atum.desktop_resource_refs_json('[{"kind":"artifact","resource_id":"same",
  "type":"file","title":"One","status":"ready"},{"kind":"artifact","resource_id":"same",
  "type":"file","title":"Two","status":"ready"}]'::jsonb), null::jsonb,
  'duplicate opaque ids fail closed');
select is(atum.desktop_resource_refs_json('[{"kind":"artifact","resource_id":"safe",
  "type":"file","title":"Extra","status":"ready","url":"https://evil.test"}]'::jsonb), null::jsonb,
  'unknown keys cannot smuggle a URL');
select is(atum.desktop_resource_refs_json('[{"resource_id":"safe","type":"file",
  "title":"Missing kind","status":"ready","presentation":{"intent":"open"}}]'::jsonb),
  null::jsonb, 'a missing required key cannot be replaced by an optional key');
insert into auth.users (id, instance_id, aud, role, email, encrypted_password,
  email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
values
  ('60606060-6060-4060-8060-606060606001', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'artifact-owner@example.test', '', now(), '{}', '{}', now(), now()),
  ('60606060-6060-4060-8060-606060606002', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'artifact-other@example.test', '', now(), '{}', '{}', now(), now());

insert into atum.conversations (id, user_id, specialist) values
  ('60606060-6060-4060-8060-606060606010', '60606060-6060-4060-8060-606060606001', 'moon'),
  ('60606060-6060-4060-8060-606060606011', '60606060-6060-4060-8060-606060606001', 'andy');
insert into atum.conversation_participants
  (conversation_id, participant_type, user_id, specialist, display_name) values
  ('60606060-6060-4060-8060-606060606010', 'user', '60606060-6060-4060-8060-606060606001', null, 'Owner'),
  ('60606060-6060-4060-8060-606060606010', 'specialist', null, 'moon', 'Moon'),
  ('60606060-6060-4060-8060-606060606011', 'user', '60606060-6060-4060-8060-606060606001', null, 'Owner'),
  ('60606060-6060-4060-8060-606060606011', 'specialist', null, 'andy', 'Andy');

insert into atum.messages (id, conversation_id, sender_type, sender_id, content, metadata) values
  ('60606060-6060-4060-8060-606060606020', '60606060-6060-4060-8060-606060606010',
   'specialist', 'moon', 'Your chart', '{"resource_refs":[{"kind":"artifact",
   "resource_id":"moon.laso:42","type":"document","title":"Lá số","status":"ready",
   "presentation":{"intent":"open"}}]}'::jsonb),
  ('60606060-6060-4060-8060-606060606021', '60606060-6060-4060-8060-606060606011',
   'specialist', 'andy', 'Sibling artifact', '{"resource_refs":[{"kind":"artifact",
   "resource_id":"sibling:99","type":"document","title":"Other","status":"ready"}]}'::jsonb);

select throws_ok(
  $$ insert into atum.messages (conversation_id, sender_type, sender_id, content, metadata)
     values ('60606060-6060-4060-8060-606060606010', 'specialist', 'moon', '',
       '{"resource_refs":[{"kind":"artifact","resource_id":"https://evil.test/x",
       "type":"file","title":"Leak","status":"ready"}]}'::jsonb) $$,
  '22023', 'invalid_resource_refs',
  'future message writes cannot persist URL-shaped resource ids');

-- Simulate an artifact-v0 row that predates migration 0060. Its unsafe ref is
-- never projected, but unrelated metadata maintenance must remain possible.
alter table atum.messages disable trigger messages_require_url_free_resource_refs;
insert into atum.messages (id, conversation_id, sender_type, sender_id, content, metadata)
values ('60606060-6060-4060-8060-606060606022',
  '60606060-6060-4060-8060-606060606010', 'specialist', 'moon', 'Legacy',
  '{"resource_refs":[{"kind":"artifact","resource_id":"../legacy","type":"file",
    "title":"Legacy","status":"ready"}]}'::jsonb);
alter table atum.messages enable trigger messages_require_url_free_resource_refs;

select lives_ok(
  $$ update atum.messages set metadata = metadata ||
       '{"specialist_dispatch":{"state":"complete"}}'::jsonb
     where id = '60606060-6060-4060-8060-606060606022' $$,
  'unrelated metadata updates do not break legacy rows whose refs remain unchanged');
select throws_ok(
  $$ update atum.messages set metadata = jsonb_set(
       metadata, '{resource_refs,0,resource_id}', '"../changed"'::jsonb)
     where id = '60606060-6060-4060-8060-606060606022' $$,
  '22023', 'invalid_resource_refs',
  'a writer must replace a legacy resource ref with the URL-free shape');

select is(
  atum.desktop_message_json('60606060-6060-4060-8060-606060606020'::uuid)
    #> '{metadata,resource_refs,0}',
  '{"kind":"artifact","resource_id":"moon.laso:42","type":"document",
    "title":"Lá số","status":"ready","presentation":{"intent":"open"}}'::jsonb,
  'the desktop message carries the safe resource card pointer');
select is(
  atum.resolve_desktop_artifact_ref(
    '60606060-6060-4060-8060-606060606001',
    '60606060-6060-4060-8060-606060606010', 'moon.laso:42', null
  ) ->> 'specialist',
  'moon', 'the resolver derives the specialist from the exact conversation');
select is(
  atum.resolve_desktop_artifact_ref(
    '60606060-6060-4060-8060-606060606001',
    '60606060-6060-4060-8060-606060606010', 'moon.laso:42', null
  ) #>> '{resource_ref,resource_id}',
  'moon.laso:42', 'the owner resolves the opaque reference in its conversation');
select is(
  atum.resolve_desktop_artifact_ref(
    '60606060-6060-4060-8060-606060606002',
    '60606060-6060-4060-8060-606060606010', 'moon.laso:42', null
  ), null::jsonb, 'another user cannot resolve the owner artifact');
select is(
  atum.resolve_desktop_artifact_ref(
    '60606060-6060-4060-8060-606060606001',
    '60606060-6060-4060-8060-606060606011', 'moon.laso:42', null
  ), null::jsonb, 'a sibling conversation cannot resolve the reference');
select is(
  atum.resolve_desktop_artifact_ref(
    '60606060-6060-4060-8060-606060606001',
    '60606060-6060-4060-8060-606060606010', 'moon.laso:42', 'stale-revision'
  ), null::jsonb, 'a supplied stale revision fails closed');
select ok(not (
  atum.resolve_desktop_artifact_ref(
    '60606060-6060-4060-8060-606060606001',
    '60606060-6060-4060-8060-606060606010', 'moon.laso:42', null
  ) ?| array['user_id','conversation_id','app_slug','url','path']
), 'resolver output exposes no user, conversation, app authority, URL, or path');

insert into atum.conversation_participants
  (conversation_id, participant_type, specialist, display_name)
values ('60606060-6060-4060-8060-606060606010', 'specialist', 'andy', 'Andy');
select is(
  atum.resolve_desktop_artifact_ref(
    '60606060-6060-4060-8060-606060606001',
    '60606060-6060-4060-8060-606060606010', 'moon.laso:42', null
  ), null::jsonb, 'a multi-specialist conversation fails the single-app authority fence');

select * from finish();
rollback;
