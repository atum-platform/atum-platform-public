begin;

create extension if not exists pgtap with schema extensions;
select plan(29);

select ok(to_regprocedure('atum.app_memory_subject_is_bound(uuid,uuid)') is not null, 'the subject binding predicate exists');
select ok(to_regprocedure('atum.promote_bound_app_memory_entry(uuid,uuid,text,text,text,text,date,text)') is not null, 'the bound promotion procedure exists');
select ok(not has_function_privilege('authenticated', 'atum.app_memory_subject_is_bound(uuid,uuid)', 'EXECUTE'), 'browser cannot probe subject bindings');
select ok(not has_function_privilege('authenticated', 'atum.promote_bound_app_memory_entry(uuid,uuid,text,text,text,text,date,text)', 'EXECUTE'), 'browser cannot promote app memory');
select ok(not has_function_privilege('anon', 'atum.promote_bound_app_memory_entry(uuid,uuid,text,text,text,text,date,text)', 'EXECUTE'), 'anonymous callers cannot promote app memory');
-- Superseded by 0038: the sensitivity-accepting primitive is no longer
-- executable by service_role, because an app must never choose the server's
-- classification. The app-facing entry point is now
-- atum.promote_conformant_app_memory_entry, covered by 0038's own suite.
select ok(not has_function_privilege('service_role', 'atum.promote_bound_app_memory_entry(uuid,uuid,text,text,text,text,date,text)', 'EXECUTE'), 'the sensitivity-accepting primitive is closed to the server route');

select set_config('test.owner_id', gen_random_uuid()::text, true);
select set_config('test.stranger_id', gen_random_uuid()::text, true);
select set_config('test.absent_id', gen_random_uuid()::text, true);
insert into auth.users (id, email, created_at, updated_at) values
  (current_setting('test.owner_id')::uuid, 'binding-owner@example.test', now(), now()),
  (current_setting('test.stranger_id')::uuid, 'binding-stranger@example.test', now(), now());
insert into atum.handles (user_id, handle, display_name) values
  (current_setting('test.owner_id')::uuid, 'binding-owner', 'Binding Owner'),
  (current_setting('test.stranger_id')::uuid, 'binding-stranger', 'Binding Stranger');

-- Only the owner ever opened a conversation with Andy. The stranger has no
-- relationship to Andy of any kind, and holds no memory grant either.
select set_config('test.andy_conversation_id', atum.ensure_specialist_conversation(
  current_setting('test.owner_id')::uuid, 'andy', 'Andy'
)::text, true);

select is(atum.app_memory_subject_is_bound('00000000-0000-4000-8000-000000000003', current_setting('test.owner_id')::uuid), true, 'a conversation with the app binds the subject');
select is(atum.app_memory_subject_is_bound('00000000-0000-4000-8000-000000000003', current_setting('test.stranger_id')::uuid), false, 'an unrelated user is not bound to the app');
select is(atum.app_memory_subject_is_bound('00000000-0000-4000-8000-000000000003', current_setting('test.absent_id')::uuid), false, 'a subject that does not exist is not bound');
select is(atum.app_memory_subject_is_bound('00000000-0000-4000-8000-000000000002', current_setting('test.owner_id')::uuid), false, 'the binding is per app, not per platform');

-- The vulnerability: Andy holds a memory.write credential and names a user it
-- has never met. Mental-health entries are exactly the category at stake.
select throws_ok(
  format(
    'select atum.promote_bound_app_memory_entry(%L::uuid, %L::uuid, %L, %L, %L, %L, current_date, %L)',
    '00000000-0000-4000-8000-000000000003', current_setting('test.stranger_id'),
    'The stranger disclosed a mental health crisis.', 'health', 'sensitive', 'user_stated', 'attack-key'
  ),
  '42501',
  'memory_subject_not_bound',
  'an app cannot write into the brain of a user it has no binding to'
);
select is(
  (select count(*)::integer from atum.memory_entries where user_id = current_setting('test.stranger_id')::uuid),
  0,
  'the refused write left no row in the stranger brain'
);
select throws_ok(
  format(
    'select atum.promote_bound_app_memory_entry(%L::uuid, %L::uuid, %L, %L, %L, %L, current_date, %L)',
    '00000000-0000-4000-8000-000000000003', current_setting('test.absent_id'),
    'Probe.', 'career', 'normal', 'inferred', 'probe-key'
  ),
  '42501',
  'memory_subject_not_bound',
  'a subject that does not exist fails with the identical error, so the endpoint cannot enumerate users'
);

-- The feature still works for a legitimately bound app.
select is(
  atum.promote_bound_app_memory_entry(
    '00000000-0000-4000-8000-000000000003', current_setting('test.owner_id')::uuid,
    'The owner is working through a sleep problem.', 'health', 'sensitive', 'user_stated', current_date, 'owner-key'
  ) ->> 'state',
  'created',
  'a bound app can still promote a memory'
);
select is(
  (select count(*)::integer from atum.memory_entries where user_id = current_setting('test.owner_id')::uuid),
  1,
  'the bound write persisted exactly one entry'
);
select is(
  (select source_specialist from atum.memory_entries where user_id = current_setting('test.owner_id')::uuid),
  'andy',
  'provenance stays server-derived from the authenticated app'
);
select is(
  (select source_app_id from atum.memory_entries where user_id = current_setting('test.owner_id')::uuid),
  '00000000-0000-4000-8000-000000000003'::uuid,
  'the source app is the caller app, never a client value'
);
select is(
  (select sensitivity::text from atum.memory_entries where user_id = current_setting('test.owner_id')::uuid),
  'sensitive',
  'a bound app can still record a sensitive entry'
);
select is(
  atum.promote_bound_app_memory_entry(
    '00000000-0000-4000-8000-000000000003', current_setting('test.owner_id')::uuid,
    'The owner is working through a sleep problem.', 'health', 'sensitive', 'user_stated', current_date, 'owner-key'
  ) ->> 'state',
  'replayed',
  'idempotent replay still returns the existing entry for a bound app'
);
select is(
  (select count(*)::integer from atum.memory_entries where user_id = current_setting('test.owner_id')::uuid),
  1,
  'replay did not duplicate the entry'
);

-- Read path: the idempotent replay is a read of a subject-scoped row, so it is
-- fenced by the same binding. An entry written during the vulnerable window
-- cannot be read back once the caller has no binding to that subject.
insert into atum.memory_entries (
  user_id, content, category, sensitivity, source_app_id, source_specialist, source_kind, source_date, promotion_key
) values (
  current_setting('test.stranger_id')::uuid, 'Pre-fix entry from the unbound window.', 'health', 'sensitive',
  '00000000-0000-4000-8000-000000000003', 'andy', 'inferred', current_date, 'legacy-key'
);
select throws_ok(
  format(
    'select atum.promote_bound_app_memory_entry(%L::uuid, %L::uuid, %L, %L, %L, %L, current_date, %L)',
    '00000000-0000-4000-8000-000000000003', current_setting('test.stranger_id'),
    'Pre-fix entry from the unbound window.', 'health', 'sensitive', 'inferred', 'legacy-key'
  ),
  '42501',
  'memory_subject_not_bound',
  'an unbound app cannot replay-read even an entry carrying its own provenance'
);
select is(
  (select count(*)::integer from atum.memory_entries where user_id = current_setting('test.stranger_id')::uuid),
  1,
  'the refusal is a fence, not a deletion of existing data'
);

select throws_ok(
  format(
    'select atum.promote_bound_app_memory_entry(%L::uuid, %L::uuid, %L, %L, %L, %L, current_date, %L)',
    '00000000-0000-4000-8000-000000000099', current_setting('test.owner_id'),
    'Quarantined app write.', 'career', 'normal', 'inferred', 'legacy-app-key'
  ),
  '42501',
  'unauthorized_memory_app',
  'a non-active app cannot promote memory at all'
);
select throws_ok(
  format(
    'select atum.promote_bound_app_memory_entry(%L::uuid, %L::uuid, %L, %L, %L, %L, current_date, %L)',
    '00000000-0000-4000-8000-000000000003', current_setting('test.owner_id'),
    'Bad category.', 'not-a-category', 'normal', 'inferred', 'bad-category-key'
  ),
  '22023',
  'invalid_memory_category',
  'an unknown category is rejected'
);
select throws_ok(
  format(
    'select atum.promote_bound_app_memory_entry(%L::uuid, %L::uuid, %L, %L, %L, %L, current_date, %L)',
    '00000000-0000-4000-8000-000000000003', current_setting('test.owner_id'),
    'Bad sensitivity.', 'career', 'not-a-sensitivity', 'inferred', 'bad-sensitivity-key'
  ),
  '22023',
  'invalid_memory_sensitivity',
  'an unknown sensitivity is rejected'
);
select throws_ok(
  format(
    'select atum.promote_bound_app_memory_entry(%L::uuid, %L::uuid, %L, %L, %L, %L, current_date, %L)',
    '00000000-0000-4000-8000-000000000003', current_setting('test.owner_id'),
    'Bad source kind.', 'career', 'normal', 'guessed', 'bad-kind-key'
  ),
  '22023',
  'invalid_memory_source_kind',
  'an unknown source kind is rejected'
);
select throws_ok(
  format(
    'select atum.promote_bound_app_memory_entry(%L::uuid, %L::uuid, %L, %L, %L, %L, current_date, %L)',
    '00000000-0000-4000-8000-000000000003', current_setting('test.owner_id'),
    'Blank key.', 'career', 'normal', 'inferred', '   '
  ),
  '22023',
  'invalid_memory_idempotency_key',
  'a blank idempotency key is rejected'
);

-- Losing the relationship closes the door again.
delete from atum.conversation_participants
where conversation_id = current_setting('test.andy_conversation_id')::uuid
  and participant_type = 'specialist';
select is(
  atum.app_memory_subject_is_bound('00000000-0000-4000-8000-000000000003', current_setting('test.owner_id')::uuid),
  false,
  'removing the app from the conversation removes the binding'
);
select throws_ok(
  format(
    'select atum.promote_bound_app_memory_entry(%L::uuid, %L::uuid, %L, %L, %L, %L, current_date, %L)',
    '00000000-0000-4000-8000-000000000003', current_setting('test.owner_id'),
    'Late write after the relationship ended.', 'career', 'normal', 'inferred', 'late-key'
  ),
  '42501',
  'memory_subject_not_bound',
  'a write is refused once the app is no longer bound to the subject'
);

select * from finish();
rollback;
