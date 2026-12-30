begin;

create extension if not exists pgtap with schema extensions;
select plan(23);

-- Shape and authority ------------------------------------------------------

select has_function('atum', 'desktop_message_metadata_json', array['jsonb'],
  'the desktop metadata filter exists as a named, reviewable seam');
select ok((
  select procedure.proconfig @> array['search_path=""']
  from pg_proc procedure
  join pg_namespace namespace on namespace.oid = procedure.pronamespace
  where namespace.nspname = 'atum' and procedure.proname = 'desktop_message_metadata_json'
), 'the metadata filter pins an empty search path');
select ok(not has_function_privilege('authenticated',
  'atum.desktop_message_metadata_json(jsonb)', 'EXECUTE'),
  'authenticated clients cannot invoke the metadata filter directly');
select ok(not has_function_privilege('anon',
  'atum.desktop_message_metadata_json(jsonb)', 'EXECUTE'),
  'anonymous callers cannot invoke the metadata filter directly');
select ok(has_function_privilege('service_role',
  'atum.desktop_message_metadata_json(jsonb)', 'EXECUTE'),
  'the hosted desktop API may project message metadata');
select ok((
  select procedure.prosecdef
  from pg_proc procedure
  join pg_namespace namespace on namespace.oid = procedure.pronamespace
  where namespace.nspname = 'atum' and procedure.proname = 'desktop_message_json'
), 'the replaced wire projection keeps definer rights');
select ok(not has_function_privilege('authenticated',
  'atum.desktop_message_json(uuid)', 'EXECUTE'),
  'the replacement does not widen the wire projection to browser roles');

-- Filter behaviour, exercised on the filter itself so every branch is named --

select is(atum.desktop_message_metadata_json(null::jsonb), null::jsonb,
  'absent metadata projects nothing');
select is(atum.desktop_message_metadata_json('{}'::jsonb), null::jsonb,
  'the default empty metadata projects nothing rather than an empty object');
select is(
  atum.desktop_message_metadata_json(
    '{"locale": "vi", "idempotency_key": "abc", "client_note": {"x": 1}}'::jsonb),
  null::jsonb,
  'metadata carrying only unlisted keys projects nothing');
select is(
  atum.desktop_message_metadata_json('{"specialist_dispatch": "not-an-object"}'::jsonb),
  null::jsonb,
  'a non-object under a listed key is refused rather than passed through');
select is(
  atum.desktop_message_metadata_json(
    '{"specialist_dispatch": {"job_id": "8f0c0a3e-0000-4000-8000-000000000001",
       "specialist": "andy", "state": "failed", "attempt": 2,
       "error_code": "changed_during_turn", "retry_generation": 3,
       "transport": "agent_session"}}'::jsonb),
  '{"specialist_dispatch": {"specialist": "andy", "state": "failed",
     "error_code": "changed_during_turn"}}'::jsonb,
  'dispatch projects render state only and strips the scheduler identifiers');
select is(
  atum.desktop_message_metadata_json(
    '{"andy_memory": {"v": 1, "outcome": "supplied", "used": true,
       "selected_entry_ids": ["8f0c0a3e-0000-4000-8000-000000000002"]}}'::jsonb),
  '{"andy_memory": {"v": 1, "outcome": "supplied", "used": true}}'::jsonb,
  'the memory receipt projects the content-free triple and nothing beside it');
select is(
  atum.desktop_message_metadata_json(
    '{"agent_session": {"session_id": "8f0c0a3e-0000-4000-8000-000000000003",
       "request_id": "8f0c0a3e-0000-4000-8000-000000000004", "state": "accepted",
       "lease_token": "8f0c0a3e-0000-4000-8000-000000000005"}}'::jsonb),
  '{"agent_session": {"session_id": "8f0c0a3e-0000-4000-8000-000000000003",
     "request_id": "8f0c0a3e-0000-4000-8000-000000000004", "state": "accepted"}}'::jsonb,
  'the resident-session outcome projects exactly the web shell fields');
select is(
  atum.desktop_message_metadata_json(
    '{"andy_memory": {"v": 1, "outcome": "unavailable", "used": false},
      "specialist_dispatch": {"specialist": "andy", "state": "completed",
        "job_id": "8f0c0a3e-0000-4000-8000-000000000006"},
      "agent_session": {"session_id": "8f0c0a3e-0000-4000-8000-000000000007",
        "request_id": "8f0c0a3e-0000-4000-8000-000000000008", "state": "accepted"},
      "locale": "vi", "handoff_packet_id": "8f0c0a3e-0000-4000-8000-000000000009"}'::jsonb),
  '{"andy_memory": {"v": 1, "outcome": "unavailable", "used": false},
    "specialist_dispatch": {"specialist": "andy", "state": "completed"},
    "agent_session": {"session_id": "8f0c0a3e-0000-4000-8000-000000000007",
      "request_id": "8f0c0a3e-0000-4000-8000-000000000008", "state": "accepted"}}'::jsonb,
  'a fully populated metadata blob projects all three safe keys and only those');

-- The wire projection itself ------------------------------------------------

insert into auth.users (id, instance_id, aud, role, email, encrypted_password, email_confirmed_at,
  raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
values ('52525252-5252-4252-8252-525252525252', '00000000-0000-0000-0000-000000000000',
  'authenticated', 'authenticated', 'ws9-metadata@example.test', '', now(), '{}', '{}', now(), now());
insert into atum.conversations (id, user_id)
values ('52525252-5252-4252-8252-000000000001', '52525252-5252-4252-8252-525252525252');
insert into atum.conversation_participants (conversation_id, participant_type, user_id, display_name)
values ('52525252-5252-4252-8252-000000000001', 'user',
  '52525252-5252-4252-8252-525252525252', 'Owner');

insert into atum.messages (id, conversation_id, sender_type, sender_id, content)
values
  ('52525252-5252-4252-8252-000000000010', '52525252-5252-4252-8252-000000000001',
   'user', '52525252-5252-4252-8252-525252525252', 'Chào Andy'),
  ('52525252-5252-4252-8252-000000000011', '52525252-5252-4252-8252-000000000001',
   'specialist', 'andy', 'Mình nhớ rồi.');

update atum.messages set metadata = '{"specialist_dispatch": {"job_id": "52525252-5252-4252-8252-0000000000aa",
  "specialist": "andy", "state": "processing", "attempt": 1}, "locale": "vi"}'::jsonb
where id = '52525252-5252-4252-8252-000000000010';
update atum.messages set metadata = '{"andy_memory": {"v": 1, "outcome": "supplied", "used": true}}'::jsonb
where id = '52525252-5252-4252-8252-000000000011';

select is(
  atum.desktop_message_json('52525252-5252-4252-8252-000000000010'::uuid) -> 'metadata',
  '{"specialist_dispatch": {"specialist": "andy", "state": "processing"}}'::jsonb,
  'the wire message carries the filtered dispatch state');
select is(
  atum.desktop_message_json('52525252-5252-4252-8252-000000000011'::uuid) -> 'metadata',
  '{"andy_memory": {"v": 1, "outcome": "supplied", "used": true}}'::jsonb,
  'the wire message carries the memory receipt the renderer needs');

update atum.messages set metadata = '{}'::jsonb
where id = '52525252-5252-4252-8252-000000000010';
select is(
  atum.desktop_message_json('52525252-5252-4252-8252-000000000010'::uuid) -> 'metadata',
  'null'::jsonb,
  'a message with no safe metadata projects an explicit null field');
select ok(
  atum.desktop_message_json('52525252-5252-4252-8252-000000000010'::uuid) ? 'metadata',
  'the metadata field is always present so the renderer needs no shape branch');

-- The rest of the 0046 wire shape is untouched by this replacement.
select is(
  (select jsonb_agg(wire.key order by wire.key)
   from jsonb_each(atum.desktop_message_json('52525252-5252-4252-8252-000000000011'::uuid)) wire),
  '["attachments", "content", "conversation_id", "created_at", "delivery", "edited_at",
    "forwarded_from", "id", "kind", "metadata", "reactions", "recalled_at",
    "reply_to_message_id", "sender", "version"]'::jsonb,
  'the wire message gains metadata and loses no 0046 field');
select is(
  atum.desktop_message_json('52525252-5252-4252-8252-000000000011'::uuid) ->> 'content',
  'Mình nhớ rồi.', 'the replacement still projects content');
select is(
  atum.desktop_message_json('52525252-5252-4252-8252-000000000011'::uuid) ->> 'delivery',
  'sent', 'the replacement still projects the server delivery state');
select is(
  atum.desktop_message_json('52525252-5252-4252-8252-000000000011'::uuid) #>> '{sender,id}',
  'andy', 'the replacement still projects the specialist sender identity');

select * from finish();
rollback;
