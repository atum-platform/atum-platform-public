begin;

create extension if not exists pgtap with schema extensions;
select plan(55);

-- ---------------------------------------------------------------------------
-- Shape and privilege surface
-- ---------------------------------------------------------------------------
select ok(to_regclass('atum.conversation_origins') is not null, 'the conversation origin ledger exists');
select ok(to_regprocedure('atum.app_subject_relationship_is_authorized(uuid,uuid)') is not null, 'the user-authored relationship predicate exists');
select ok(to_regprocedure('atum.ensure_app_specialist_conversation(uuid,uuid)') is not null, 'the gated app-facing minting path exists');
select ok(to_regprocedure('atum.ensure_user_specialist_conversation(uuid,text,text)') is not null, 'the user-authenticated minting path exists');

select ok(not has_table_privilege('authenticated', 'atum.conversation_origins', 'SELECT'), 'the browser cannot read conversation provenance');
select ok(not has_table_privilege('service_role', 'atum.conversation_origins', 'INSERT'), 'conversation provenance is definer-written, never route-written');
select ok(
  (select relrowsecurity from pg_class where oid = 'atum.conversation_origins'::regclass),
  'the origin ledger has row level security enabled'
);

-- The raw minter is the ungated one. Every route reaches the database as
-- service_role, so revoking it there is what makes the fence structural rather
-- than a route convention.
select ok(
  not has_function_privilege('service_role', 'atum.ensure_specialist_conversation(uuid,text,text)', 'EXECUTE'),
  'no route can reach the ungated conversation minter'
);
select ok(not has_function_privilege('authenticated', 'atum.ensure_specialist_conversation(uuid,text,text)', 'EXECUTE'), 'the browser cannot reach the ungated conversation minter');
select ok(has_function_privilege('service_role', 'atum.ensure_app_specialist_conversation(uuid,uuid)', 'EXECUTE'), 'the app-facing route can call the gated minting path');
select ok(has_function_privilege('service_role', 'atum.ensure_user_specialist_conversation(uuid,text,text)', 'EXECUTE'), 'the user-authenticated route can call its minting path');
select ok(not has_function_privilege('authenticated', 'atum.ensure_app_specialist_conversation(uuid,uuid)', 'EXECUTE'), 'the browser cannot mint an app conversation');
select ok(not has_function_privilege('anon', 'atum.ensure_app_specialist_conversation(uuid,uuid)', 'EXECUTE'), 'anonymous callers cannot mint an app conversation');
select ok(not has_function_privilege('authenticated', 'atum.app_subject_relationship_is_authorized(uuid,uuid)', 'EXECUTE'), 'the browser cannot probe relationship authority');

-- ---------------------------------------------------------------------------
-- Fixtures. Only `owner` ever opened a conversation with Andy. `stranger` has
-- no relationship to Andy of any kind. `absent` does not exist at all.
-- ---------------------------------------------------------------------------
select set_config('test.owner_id', gen_random_uuid()::text, true);
select set_config('test.stranger_id', gen_random_uuid()::text, true);
select set_config('test.interested_id', gen_random_uuid()::text, true);
select set_config('test.absent_id', gen_random_uuid()::text, true);
insert into auth.users (id, email, created_at, updated_at) values
  (current_setting('test.owner_id')::uuid, 'conv-owner@example.test', now(), now()),
  (current_setting('test.stranger_id')::uuid, 'conv-stranger@example.test', now(), now()),
  (current_setting('test.interested_id')::uuid, 'conv-interested@example.test', now(), now());
-- Enroll these synthetic Atum users before specialist admission (no app link is created).
update auth.users set email_confirmed_at = now() where id in (
  current_setting('test.owner_id')::uuid,
  current_setting('test.stranger_id')::uuid,
  current_setting('test.interested_id')::uuid
);
select atum.ensure_account_membership(id, extensions.digest(id::text, 'sha256'), null, 1)
from auth.users where id in (
  current_setting('test.owner_id')::uuid,
  current_setting('test.stranger_id')::uuid,
  current_setting('test.interested_id')::uuid
);
insert into atum.handles (user_id, handle, display_name) values
  (current_setting('test.owner_id')::uuid, 'conv-owner', 'Conversation Owner'),
  (current_setting('test.stranger_id')::uuid, 'conv-stranger', 'Conversation Stranger'),
  (current_setting('test.interested_id')::uuid, 'conv-interested', 'Interested User');

select set_config('test.owner_conversation', atum.ensure_user_specialist_conversation(
  current_setting('test.owner_id')::uuid, 'andy', 'Andy'
)::text, true);

select is(
  (select origin from atum.conversation_origins where conversation_id = current_setting('test.owner_conversation')::uuid),
  'user',
  'the user-authenticated path records user origin'
);

-- ---------------------------------------------------------------------------
-- THE BYPASS. Step 1 of the two-step attack: an app holding messages.write
-- posts with no conversation_id and names a user it has never met.
-- ---------------------------------------------------------------------------
select throws_ok(
  format(
    'select atum.ensure_app_specialist_conversation(%L::uuid, %L::uuid)',
    '00000000-0000-4000-8000-000000000003', current_setting('test.stranger_id')
  ),
  '42501',
  'app_conversation_not_authorized',
  'step 1 of the bypass fails: an app cannot mint a conversation for an unrelated user'
);
select is(
  (select count(*)::integer from atum.conversations
    where user_id = current_setting('test.stranger_id')::uuid and specialist = 'andy'),
  0,
  'the refused mint created no conversation'
);
select is(
  (select count(*)::integer from atum.conversation_participants
    where user_id = current_setting('test.stranger_id')::uuid),
  0,
  'the refused mint created no participant pair'
);

-- Step 2 would only have worked because step 1 manufactured the pair. Prove it
-- is still closed on its own terms.
select is(
  atum.app_memory_subject_is_bound('00000000-0000-4000-8000-000000000003', current_setting('test.stranger_id')::uuid),
  false,
  'step 2 of the bypass fails: the stranger is still not a bound memory subject'
);
select throws_ok(
  format(
    'select atum.promote_bound_app_memory_entry(%L::uuid, %L::uuid, %L, %L, %L, %L, current_date, %L)',
    '00000000-0000-4000-8000-000000000003', current_setting('test.stranger_id'),
    'Two-step bypass attempt.', 'health', 'sensitive', 'user_stated', 'bypass-key'
  ),
  '42501',
  'memory_subject_not_bound',
  'the full two-step bypass writes nothing into an unrelated brain'
);
select is(
  (select count(*)::integer from atum.memory_entries where user_id = current_setting('test.stranger_id')::uuid),
  0,
  'the stranger brain is empty after the full attack sequence'
);

-- Non-enumerating: a subject that does not exist fails identically, including
-- the foreign-key path that would otherwise distinguish it.
select throws_ok(
  format(
    'select atum.ensure_app_specialist_conversation(%L::uuid, %L::uuid)',
    '00000000-0000-4000-8000-000000000003', current_setting('test.absent_id')
  ),
  '42501',
  'app_conversation_not_authorized',
  'a subject that does not exist fails with the identical error, so the endpoint cannot enumerate users'
);
select throws_ok(
  format(
    'select atum.ensure_app_specialist_conversation(%L::uuid, %L::uuid)',
    '00000000-0000-4000-8000-000000000099', current_setting('test.owner_id')
  ),
  '42501',
  'unauthorized_conversation_app',
  'a disabled app cannot mint a conversation at all'
);

-- ---------------------------------------------------------------------------
-- The legitimate flows still work.
-- ---------------------------------------------------------------------------
-- (i) The user opened the conversation in the shell. The app may attach to it
-- without knowing its id, which is the real reason the bootstrap branch exists.
select is(
  atum.app_subject_relationship_is_authorized('00000000-0000-4000-8000-000000000003', current_setting('test.owner_id')::uuid),
  true,
  'a conversation the user opened authorizes the app'
);
select is(
  atum.ensure_app_specialist_conversation(
    '00000000-0000-4000-8000-000000000003', current_setting('test.owner_id')::uuid
  ),
  current_setting('test.owner_conversation')::uuid,
  'the app resolves the user-opened conversation instead of minting a second one'
);
select is(
  (select origin from atum.conversation_origins where conversation_id = current_setting('test.owner_conversation')::uuid),
  'user',
  'resolving a user-opened conversation does not downgrade its origin to app'
);
select is(
  (select count(*)::integer from atum.conversations
    where user_id = current_setting('test.owner_id')::uuid and specialist = 'andy'),
  1,
  'no duplicate conversation was created'
);
select is(
  atum.app_memory_subject_is_bound('00000000-0000-4000-8000-000000000003', current_setting('test.owner_id')::uuid),
  true,
  'the owner remains a bound memory subject'
);
select is(
  atum.promote_bound_app_memory_entry(
    '00000000-0000-4000-8000-000000000003', current_setting('test.owner_id')::uuid,
    'The owner is working through a sleep problem.', 'health', 'sensitive', 'user_stated', current_date, 'owner-key'
  ) ->> 'state',
  'created',
  'the memory feature still works for a user-authorized subject'
);

-- (ii) True first contact: the user declared interest but has never opened a
-- conversation. The app may cold-open the thread -- this is the bootstrap the
-- endpoint exists for, and it is preserved.
insert into atum.specialist_interest (user_id, specialist)
values (current_setting('test.interested_id')::uuid, 'andy');
select is(
  atum.app_subject_relationship_is_authorized('00000000-0000-4000-8000-000000000003', current_setting('test.interested_id')::uuid),
  true,
  'declared interest is a user-authored relationship'
);
select set_config('test.bootstrap_conversation', atum.ensure_app_specialist_conversation(
  '00000000-0000-4000-8000-000000000003', current_setting('test.interested_id')::uuid
)::text, true);
select ok(
  current_setting('test.bootstrap_conversation') is not null,
  'the legitimate first-contact bootstrap still mints a conversation'
);
select is(
  (select origin from atum.conversation_origins where conversation_id = current_setting('test.bootstrap_conversation')::uuid),
  'app',
  'a conversation the app minted is recorded as app origin'
);
select is(
  (select origin_app_id from atum.conversation_origins where conversation_id = current_setting('test.bootstrap_conversation')::uuid),
  '00000000-0000-4000-8000-000000000003'::uuid,
  'the minting app is recorded server-side'
);
select is(
  (select count(*)::integer from atum.conversation_participants
    where conversation_id = current_setting('test.bootstrap_conversation')::uuid),
  2,
  'the bootstrap still creates the user and specialist participant pair'
);
select is(
  atum.ensure_app_specialist_conversation(
    '00000000-0000-4000-8000-000000000003', current_setting('test.interested_id')::uuid
  ),
  current_setting('test.bootstrap_conversation')::uuid,
  'the bootstrap is idempotent'
);

-- (iii) A live installation authorizes the app. Dormant today by design, so it
-- is proved here rather than assumed.
select set_config('test.installed_id', gen_random_uuid()::text, true);
insert into auth.users (id, email, created_at, updated_at)
values (current_setting('test.installed_id')::uuid, 'conv-installed@example.test', now(), now());
-- Enroll these synthetic Atum users before specialist admission (no app link is created).
update auth.users set email_confirmed_at = now() where id in (current_setting('test.installed_id')::uuid);
select atum.ensure_account_membership(id, extensions.digest(id::text, 'sha256'), null, 1)
from auth.users where id in (current_setting('test.installed_id')::uuid);
insert into atum.handles (user_id, handle, display_name)
values (current_setting('test.installed_id')::uuid, 'conv-installed', 'Installed User');
select is(
  atum.app_subject_relationship_is_authorized('00000000-0000-4000-8000-000000000003', current_setting('test.installed_id')::uuid),
  false,
  'a user with no relationship at all is not authorized'
);
select is(
  (select installation_status from atum.resolve_or_create_app_installation(
    '00000000-0000-4000-8000-000000000003', current_setting('test.installed_id')::uuid
  )),
  'active',
  'the canonical installation resolver provisions a live installation'
);
select is(
  atum.app_subject_relationship_is_authorized('00000000-0000-4000-8000-000000000003', current_setting('test.installed_id')::uuid),
  true,
  'a live installation is a user-authored relationship'
);
select is(
  atum.revoke_app_installation(
    '00000000-0000-4000-8000-000000000003', current_setting('test.installed_id')::uuid,
    'owner_request', 'test-revoke-key'
  ),
  true,
  'the installation can be revoked through the canonical path'
);
select is(
  atum.app_subject_relationship_is_authorized('00000000-0000-4000-8000-000000000003', current_setting('test.installed_id')::uuid),
  false,
  'a revoked installation stops authorizing the app'
);

-- ---------------------------------------------------------------------------
-- Fence 2 standing alone. Even if a participant pair is manufactured by some
-- other means, an app-origin conversation does not by itself authorize memory.
-- ---------------------------------------------------------------------------
select set_config('test.cold_id', gen_random_uuid()::text, true);
insert into auth.users (id, email, created_at, updated_at)
values (current_setting('test.cold_id')::uuid, 'conv-cold@example.test', now(), now());
-- Enroll these synthetic Atum users before specialist admission (no app link is created).
update auth.users set email_confirmed_at = now() where id in (current_setting('test.cold_id')::uuid);
select atum.ensure_account_membership(id, extensions.digest(id::text, 'sha256'), null, 1)
from auth.users where id in (current_setting('test.cold_id')::uuid);
insert into atum.handles (user_id, handle, display_name)
values (current_setting('test.cold_id')::uuid, 'conv-cold', 'Cold Subject');
-- Simulate a caller that reaches the raw minter anyway (a superuser fixture,
-- an edge function, a future route) and marks the result app-origin.
select set_config('test.cold_conversation', atum.ensure_specialist_conversation(
  current_setting('test.cold_id')::uuid, 'andy', 'Andy'
)::text, true);
insert into atum.conversation_origins (conversation_id, origin, origin_app_id)
values (
  current_setting('test.cold_conversation')::uuid, 'app',
  '00000000-0000-4000-8000-000000000003'
);
select is(
  (select count(*)::integer from atum.conversation_participants
    where conversation_id = current_setting('test.cold_conversation')::uuid),
  2,
  'the manufactured participant pair exists');
select is(
  atum.app_memory_subject_is_bound('00000000-0000-4000-8000-000000000003', current_setting('test.cold_id')::uuid),
  false,
  'a participant pair inside an app-minted conversation does not authorize memory'
);
select throws_ok(
  format(
    'select atum.promote_bound_app_memory_entry(%L::uuid, %L::uuid, %L, %L, %L, %L, current_date, %L)',
    '00000000-0000-4000-8000-000000000003', current_setting('test.cold_id'),
    'Cold-open memory write.', 'health', 'sensitive', 'inferred', 'cold-key'
  ),
  '42501',
  'memory_subject_not_bound',
  'the app cannot write memory for a subject it only cold-opened a thread with'
);

-- The moment the subject actually replies, the relationship is real and the app
-- becomes bound. This is what keeps the bootstrap useful rather than a dead end.
insert into atum.messages (conversation_id, sender_type, sender_id, content)
values (
  current_setting('test.cold_conversation')::uuid, 'user',
  current_setting('test.cold_id'), 'Hi Andy.'
);
select is(
  atum.app_subject_relationship_is_authorized('00000000-0000-4000-8000-000000000003', current_setting('test.cold_id')::uuid),
  true,
  'the subject speaking in the thread authorizes the app'
);
select is(
  atum.app_memory_subject_is_bound('00000000-0000-4000-8000-000000000003', current_setting('test.cold_id')::uuid),
  true,
  'a cold-opened thread becomes a memory binding once the subject replies'
);
select is(
  atum.promote_bound_app_memory_entry(
    '00000000-0000-4000-8000-000000000003', current_setting('test.cold_id')::uuid,
    'Said hello.', 'career', 'normal', 'user_stated', current_date, 'cold-reply-key'
  ) ->> 'state',
  'created',
  'the app can record memory once the subject has spoken to it'
);
-- A message the *app* sent is not the subject speaking.
select is(
  atum.app_subject_relationship_is_authorized('00000000-0000-4000-8000-000000000002', current_setting('test.cold_id')::uuid),
  false,
  'the participation signal is per app, not per platform'
);

-- ---------------------------------------------------------------------------
-- The binding is still per app, and provenance stays server-derived.
-- ---------------------------------------------------------------------------
select is(
  atum.app_memory_subject_is_bound('00000000-0000-4000-8000-000000000002', current_setting('test.owner_id')::uuid),
  false,
  'the memory binding remains per app, not per platform'
);
select throws_ok(
  format(
    'select atum.ensure_app_specialist_conversation(%L::uuid, %L::uuid)',
    '00000000-0000-4000-8000-000000000002', current_setting('test.owner_id')
  ),
  '42501',
  'app_conversation_not_authorized',
  'an app cannot ride another app relationship to mint its own conversation'
);
select is(
  (select conversation.specialist
     from atum.conversations conversation
    where conversation.id = current_setting('test.bootstrap_conversation')::uuid),
  'andy',
  'the minted conversation carries the authenticated app slug, never a client value'
);

-- ---------------------------------------------------------------------------
-- Integrity of the origin ledger itself.
-- ---------------------------------------------------------------------------
select throws_ok(
  format(
    'insert into atum.conversation_origins (conversation_id, origin) values (%L::uuid, %L)',
    gen_random_uuid(), 'user'
  ),
  '23503',
  null,
  'an origin row cannot name a conversation that does not exist'
);
select throws_ok(
  format(
    'insert into atum.conversation_origins (conversation_id, origin, origin_app_id) values (%L::uuid, %L, null)',
    gen_random_uuid(), 'app'
  ),
  '23514',
  null,
  'an app-origin row must name the minting app'
);
select throws_ok(
  format(
    'insert into atum.conversation_origins (conversation_id, origin) values (%L::uuid, %L)',
    current_setting('test.owner_conversation'), 'platform'
  ),
  '23514',
  null,
  'origin is a closed vocabulary'
);
select is(
  (select count(*)::integer from atum.conversation_origins
    where conversation_id = current_setting('test.owner_conversation')::uuid),
  1,
  'a conversation carries exactly one origin'
);

-- ---------------------------------------------------------------------------
-- The assistant is not jailed. Trợ lý writes for a server-resolved owner and
-- `/api/mention` runs in group conversations with no specialist participant;
-- neither passes through these functions, and a direct entry still lands.
-- ---------------------------------------------------------------------------
insert into atum.memory_entries (
  user_id, content, category, sensitivity, source_app_id, source_specialist, source_kind, source_date
) values (
  current_setting('test.stranger_id')::uuid, 'Assistant note for a server-resolved owner.',
  'career', 'normal', '00000000-0000-4000-8000-000000000001', 'troly', 'inferred', current_date
);
select is(
  (select count(*)::integer from atum.memory_entries
    where user_id = current_setting('test.stranger_id')::uuid and source_specialist = 'troly'),
  1,
  'the assistant path is untouched by the app-facing fence'
);

select * from finish();
rollback;
