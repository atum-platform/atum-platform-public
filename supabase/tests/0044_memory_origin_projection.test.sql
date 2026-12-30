begin;

create extension if not exists pgtap with schema extensions;
select plan(30);

select ok(
  to_regprocedure('atum.load_specialist_turn_context(uuid,uuid)') is not null,
  'the canonical two-argument context loader exists'
);
select is(
  (
    select count(*)::integer
    from pg_proc procedure
    join pg_namespace namespace on namespace.oid = procedure.pronamespace
    where namespace.nspname = 'atum'
      and procedure.proname = 'load_specialist_turn_context'
  ),
  1,
  '0044 creates no context-loader overload'
);
select ok(
  (select prosecdef from pg_proc where oid = 'atum.load_specialist_turn_context(uuid,uuid)'::regprocedure),
  'the replacement remains security definer'
);
select ok(
  exists (
    select 1
    from pg_proc procedure,
         unnest(procedure.proconfig) setting
    where procedure.oid = 'atum.load_specialist_turn_context(uuid,uuid)'::regprocedure
      and setting = 'TimeZone=UTC'
  ),
  'the context loader emits deterministic UTC timestamp bytes'
);
select ok(
  has_function_privilege('service_role', 'atum.load_specialist_turn_context(uuid,uuid)', 'EXECUTE'),
  'service_role retains context-loader authority'
);
select ok(
  not has_function_privilege('authenticated', 'atum.load_specialist_turn_context(uuid,uuid)', 'EXECUTE'),
  'authenticated callers remain denied'
);
select ok(
  not has_function_privilege('anon', 'atum.load_specialist_turn_context(uuid,uuid)', 'EXECUTE'),
  'anonymous callers remain denied'
);
select ok(
  not has_function_privilege('public', 'atum.load_specialist_turn_context(uuid,uuid)', 'EXECUTE'),
  'PUBLIC retains no context-loader authority'
);
select ok(
  to_regclass('atum.memory_origin_projections') is null,
  '0044 creates no parallel origin truth table'
);

insert into auth.users (id, email, created_at, updated_at)
values ('44000000-0000-4000-8000-000000000001', 'p4-origin-owner@example.test', now(), now());
-- Enroll these synthetic Atum users before specialist admission (no app link is created).
update auth.users set email_confirmed_at = now() where id in ('44000000-0000-4000-8000-000000000001');
select atum.ensure_account_membership(id, extensions.digest(id::text, 'sha256'), null, 1)
from auth.users where id in ('44000000-0000-4000-8000-000000000001');

insert into atum.apps (id, slug, display_name, verification_tier)
values
  ('44000000-0000-4000-8000-000000000010', 'p4-origin-target', 'P4 Origin Target', 'verified'),
  ('44000000-0000-4000-8000-000000000020', 'p4-origin-source', 'Origin Before', 'verified');
insert into atum.app_versions (
  id, app_id, version, runtime_kind, protocol_version, config_digest,
  status, conformance_status, conformance_evidence_digest
) values
  (
    '44000000-0000-4000-8000-000000000011',
    '44000000-0000-4000-8000-000000000010',
    '1.0.0', 'internal', 9, repeat('4', 64), 'approved', 'passed', repeat('5', 64)
  ),
  (
    '44000000-0000-4000-8000-000000000021',
    '44000000-0000-4000-8000-000000000020',
    '1.0.0', 'internal', 9, repeat('6', 64), 'approved', 'passed', repeat('7', 64)
  );
update atum.apps
set active_version_id = case id
      when '44000000-0000-4000-8000-000000000010' then '44000000-0000-4000-8000-000000000011'::uuid
      else '44000000-0000-4000-8000-000000000021'::uuid
    end,
    status = 'active', disabled_reason = null
where id in (
  '44000000-0000-4000-8000-000000000010',
  '44000000-0000-4000-8000-000000000020'
);

select set_config('test.p4_origin_conversation', atum.ensure_specialist_conversation(
  '44000000-0000-4000-8000-000000000001', 'p4-origin-target', 'P4 Origin Target'
)::text, true);
insert into atum.memory_entries (
  id, user_id, content, category, sensitivity, source_app_id,
  source_specialist, source_kind, source_date, created_at
) values (
  '44000000-0000-4000-8000-000000000030',
  '44000000-0000-4000-8000-000000000001',
  'Memory with server-owned origin', 'career', 'normal',
  '44000000-0000-4000-8000-000000000020',
  'p4-origin-source', 'user_stated', date '2020-01-02',
  timestamptz '2026-08-09 10:00:00.123+00'
);
select is(
  atum.set_app_memory_grant(
    '44000000-0000-4000-8000-000000000001', 'p4-origin-target', 'career', 'normal'
  )->>'state',
  'granted',
  'the fixture grants the target app normal career memory'
);

insert into atum.messages (id, conversation_id, sender_type, sender_id, content)
values (
  '44000000-0000-4000-8000-000000000031',
  current_setting('test.p4_origin_conversation')::uuid,
  'user', '44000000-0000-4000-8000-000000000001', 'Load origin projection'
);
select set_config('test.p4_origin_job', (
  select id::text from atum.claim_specialist_turn_job(
    '44000000-0000-4000-8000-000000000031', 'p4-origin-target', 300
  )
), true);
select set_config('test.p4_origin_lease', (
  select lease_token::text from atum.specialist_turn_jobs
  where id = current_setting('test.p4_origin_job')::uuid
), true);
select set_config('test.p4_origin_context', atum.load_specialist_turn_context(
  current_setting('test.p4_origin_job')::uuid,
  current_setting('test.p4_origin_lease')::uuid
)::text, true);

select is(
  jsonb_array_length(current_setting('test.p4_origin_context')::jsonb->'shared_memory'),
  1,
  'the provider-facing memory selection is preserved'
);
select is(
  jsonb_array_length(current_setting('test.p4_origin_context')::jsonb->'memory_origins'),
  1,
  'one parallel host-only origin is returned'
);
select is(
  (
    select count(*)::integer
    from jsonb_object_keys(current_setting('test.p4_origin_context')::jsonb#>'{memory_origins,0}')
  ),
  4,
  'each host-only origin has exactly the four frozen projection keys'
);
select ok(
  not ((current_setting('test.p4_origin_context')::jsonb#>'{memory_origins,0}') ? 'source_date'),
  'the app-authored source_date is absent from the host origin object'
);
select ok(
  not ((current_setting('test.p4_origin_context')::jsonb#>'{shared_memory,0}') ?| array[
    'source_app_id', 'source_app_name', 'recorded_at'
  ]),
  'provider-facing shared memory is not widened with origin fields'
);
select is(
  current_setting('test.p4_origin_context')::jsonb#>>'{memory_origins,0,entry_id}',
  '44000000-0000-4000-8000-000000000030',
  'the origin is keyed by the selected entry ID'
);
select is(
  current_setting('test.p4_origin_context')::jsonb#>>'{memory_origins,0,source_app_id}',
  '44000000-0000-4000-8000-000000000020',
  'the origin carries the server-owned writing app ID'
);
select is(
  current_setting('test.p4_origin_context')::jsonb#>>'{memory_origins,0,source_app_name}',
  'Origin Before',
  'the origin resolves the live registry display name at selection time'
);
select is(
  (current_setting('test.p4_origin_context')::jsonb#>>'{memory_origins,0,recorded_at}')::timestamptz,
  timestamptz '2026-08-09 10:00:00.123+00',
  'recorded_at is the exact server receipt instant'
);
select is(
  current_setting('test.p4_origin_context')::jsonb#>>'{memory_origins,0,recorded_at}',
  '2026-08-09T10:00:00.123+00:00',
  'recorded_at has deterministic UTC JSON bytes'
);
select isnt(
  (current_setting('test.p4_origin_context')::jsonb#>>'{memory_origins,0,recorded_at}')::date,
  date '2020-01-02',
  'recorded_at never substitutes the app-authored source_date'
);
select is(
  (select count(*)::integer from atum.memory_accesses
   where job_id = current_setting('test.p4_origin_job')::uuid),
  1,
  'the context load still records one disclosure-ledger row'
);
select ok(
  not ((select context_snapshot from atum.specialist_turn_jobs
        where id = current_setting('test.p4_origin_job')::uuid)::text ~ 'source_app_name|recorded_at'),
  'the durable context snapshot is not widened with mutable display metadata'
);

update atum.apps set display_name = 'Origin After'
where id = '44000000-0000-4000-8000-000000000020';
insert into atum.messages (id, conversation_id, sender_type, sender_id, content)
values (
  '44000000-0000-4000-8000-000000000032',
  current_setting('test.p4_origin_conversation')::uuid,
  'user', '44000000-0000-4000-8000-000000000001', 'Reload renamed origin'
);
select set_config('test.p4_origin_renamed_job', (
  select id::text from atum.claim_specialist_turn_job(
    '44000000-0000-4000-8000-000000000032', 'p4-origin-target', 300
  )
), true);
select set_config('test.p4_origin_renamed_context', atum.load_specialist_turn_context(
  current_setting('test.p4_origin_renamed_job')::uuid,
  (select lease_token from atum.specialist_turn_jobs
   where id = current_setting('test.p4_origin_renamed_job')::uuid)
)::text, true);
select is(
  current_setting('test.p4_origin_renamed_context')::jsonb#>>'{memory_origins,0,source_app_name}',
  'Origin After',
  'a later selection observes the renamed live registry display name'
);
select is(
  current_setting('test.p4_origin_renamed_context')::jsonb#>>'{shared_memory,0,content}',
  'Memory with server-owned origin',
  'renaming an app does not alter provider-facing memory content'
);

insert into atum.memory_entries (
  id, user_id, content, category, sensitivity, source_app_id,
  source_specialist, source_kind, source_date, created_at
)
select
  gen_random_uuid(), '44000000-0000-4000-8000-000000000001',
  'Cap fixture ' || counter, 'career', 'normal',
  '44000000-0000-4000-8000-000000000020',
  'p4-origin-source', 'user_stated', current_date,
  timestamptz '2026-08-09 11:00:00+00' + counter * interval '1 second'
from generate_series(1, 50) counter;
insert into atum.messages (id, conversation_id, sender_type, sender_id, content)
values (
  '44000000-0000-4000-8000-000000000033',
  current_setting('test.p4_origin_conversation')::uuid,
  'user', '44000000-0000-4000-8000-000000000001', 'Load capped origins'
);
select set_config('test.p4_origin_cap_job', (
  select id::text from atum.claim_specialist_turn_job(
    '44000000-0000-4000-8000-000000000033', 'p4-origin-target', 300
  )
), true);
select set_config('test.p4_origin_cap_context', atum.load_specialist_turn_context(
  current_setting('test.p4_origin_cap_job')::uuid,
  (select lease_token from atum.specialist_turn_jobs
   where id = current_setting('test.p4_origin_cap_job')::uuid)
)::text, true);

select is(
  current_setting('test.p4_origin_cap_context')::jsonb->>'memory_truncated',
  'true',
  'the 51st eligible row preserves the truncation signal'
);
select is(
  jsonb_array_length(current_setting('test.p4_origin_cap_context')::jsonb->'shared_memory'),
  50,
  'provider-facing memory remains capped at 50 entries'
);
select is(
  jsonb_array_length(current_setting('test.p4_origin_cap_context')::jsonb->'memory_origins'),
  50,
  'the parallel origin projection remains capped at the same 50 entries'
);
select is(
  (
    select count(*)::integer
    from jsonb_array_elements(current_setting('test.p4_origin_cap_context')::jsonb->'shared_memory') memory
    join jsonb_array_elements(current_setting('test.p4_origin_cap_context')::jsonb->'memory_origins') origin
      on origin->>'entry_id' = memory->>'entry_id'
  ),
  50,
  'every disclosed memory has exactly one origin keyed by entry ID'
);
select is(
  (select count(*)::integer from atum.memory_accesses
   where job_id = current_setting('test.p4_origin_cap_job')::uuid),
  50,
  'the capped load still writes exactly 50 disclosure-ledger rows'
);

select * from finish();
rollback;
