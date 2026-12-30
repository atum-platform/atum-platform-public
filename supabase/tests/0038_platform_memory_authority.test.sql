begin;

create extension if not exists pgtap with schema extensions;
select plan(42);

select ok(
  to_regprocedure('atum.promote_conformant_app_memory_entry(uuid,uuid,text,text,text,text,date,text,integer)') is not null,
  'the conformant app-memory authority exists'
);
select ok(
  has_function_privilege('service_role', 'atum.promote_app_memory_entry(uuid,uuid,text,text,text,text,date,text)', 'EXECUTE'),
  'the legacy signature remains available only as a conformant rollback wrapper during the compatibility window'
);
select ok(
  not has_function_privilege('service_role', 'atum.promote_bound_app_memory_entry(uuid,uuid,text,text,text,text,date,text)', 'EXECUTE'),
  'service_role cannot call the unclassified bound-write core directly'
);
select ok(
  has_function_privilege('service_role', 'atum.promote_conformant_app_memory_entry(uuid,uuid,text,text,text,text,date,text,integer)', 'EXECUTE'),
  'the authenticated server route can use the conformant promotion authority'
);
select ok(
  not has_function_privilege('authenticated', 'atum.promote_conformant_app_memory_entry(uuid,uuid,text,text,text,text,date,text,integer)', 'EXECUTE'),
  'browser callers cannot promote memory directly'
);
select ok(
  not has_function_privilege('anon', 'atum.promote_conformant_app_memory_entry(uuid,uuid,text,text,text,text,date,text,integer)', 'EXECUTE'),
  'anonymous callers cannot promote memory directly'
);

-- The P3 memory pane already has a server read-receipt ledger. P4 must not
-- create a competing truth source.
select ok(to_regclass('atum.memory_accesses') is not null, 'the canonical memory read-receipt ledger already exists');
select ok(
  exists (
    select 1 from information_schema.columns
    where table_schema = 'atum' and table_name = 'memory_accesses' and column_name = 'read_at'
  ),
  'memory receipts already carry the server read timestamp'
);
select ok(
  not exists (
    select 1 from atum.memory_entries
    where category in ('health', 'concern', 'spiritual')
      and sensitivity <> 'sensitive'
  ),
  'the upgrade leaves no protected category below the sensitivity floor'
);
select ok(
  exists (
    select 1 from pg_constraint
    where conname = 'memory_entries_protected_category_floor'
      and conrelid = 'atum.memory_entries'::regclass
      and convalidated
  ),
  'a validated table constraint makes the protected-category floor structural'
);

select set_config('test.p4_owner', gen_random_uuid()::text, true);
insert into auth.users (id, email, created_at, updated_at)
values (current_setting('test.p4_owner')::uuid, 'p4-owner@example.test', now(), now());
insert into atum.handles (user_id, handle, display_name)
values (current_setting('test.p4_owner')::uuid, 'p4-owner', 'P4 Owner');

insert into atum.apps (id, slug, display_name, verification_tier)
values ('38000000-0000-4000-8000-000000000001', 'p4-memory', 'P4 Memory', 'verified');
insert into atum.app_versions (
  id, app_id, version, runtime_kind, protocol_version, config_digest,
  status, conformance_status, conformance_evidence_digest
) values (
  '38000000-0000-4000-8000-000000000002',
  '38000000-0000-4000-8000-000000000001',
  '1.0.0', 'internal', 7, repeat('7', 64), 'approved', 'passed', repeat('8', 64)
);
update atum.apps
set active_version_id = '38000000-0000-4000-8000-000000000002',
    status = 'active', disabled_reason = null
where id = '38000000-0000-4000-8000-000000000001';
select set_config('test.p4_conversation', atum.ensure_user_specialist_conversation(
  current_setting('test.p4_owner')::uuid, 'p4-memory', 'P4 Memory'
)::text, true);

select throws_ok(
  format(
    'insert into atum.memory_entries (user_id,content,category,sensitivity,source_app_id,source_specialist,source_kind,source_date,promotion_key) values (%L::uuid,%L,%L,%L,%L::uuid,%L,%L,current_date,%L)',
    current_setting('test.p4_owner'), 'Direct protected downgrade.', 'health', 'normal',
    '38000000-0000-4000-8000-000000000001', 'p4-memory', 'inferred', 'direct-floor-key'
  ),
  '23514', null,
  'a direct insert cannot bypass the protected-category sensitivity floor'
);
select is(
  (select count(*)::integer from atum.memory_entries where promotion_key = 'direct-floor-key'),
  0,
  'a structurally rejected downgrade writes no memory'
);

select is(
  atum.promote_app_memory_entry(
    '38000000-0000-4000-8000-000000000001', current_setting('test.p4_owner')::uuid,
    'Legacy writer health entry.', 'health', 'normal', 'user_stated', current_date, 'legacy-wrapper-key'
  ) #>> '{memory,sensitivity}',
  'sensitive',
  'the temporary legacy wrapper delegates to conformant server classification'
);

select is(
  atum.promote_conformant_app_memory_entry(
    '38000000-0000-4000-8000-000000000001', current_setting('test.p4_owner')::uuid,
    'Health entry supplied with a lower sensitivity.', 'health', 'normal', 'user_stated',
    date '2020-01-02', 'health-key', 7
  ) #>> '{memory,sensitivity}',
  'sensitive',
  'health is forced sensitive server-side'
);
select is(
  atum.promote_conformant_app_memory_entry(
    '38000000-0000-4000-8000-000000000001', current_setting('test.p4_owner')::uuid,
    'Concern entry.', 'concern', 'normal', 'inferred', current_date, 'concern-key', 7
  ) #>> '{memory,sensitivity}',
  'sensitive',
  'concern is forced sensitive server-side'
);
select is(
  atum.promote_conformant_app_memory_entry(
    '38000000-0000-4000-8000-000000000001', current_setting('test.p4_owner')::uuid,
    'Spiritual entry.', 'spiritual', 'normal', 'user_stated', current_date, 'spiritual-key', 7
  ) #>> '{memory,sensitivity}',
  'sensitive',
  'spiritual is forced sensitive server-side'
);
select is(
  atum.promote_conformant_app_memory_entry(
    '38000000-0000-4000-8000-000000000001', current_setting('test.p4_owner')::uuid,
    'Preference entry.', 'preference', 'normal', 'user_stated', current_date, 'preference-key', 7
  ) #>> '{memory,sensitivity}',
  'normal',
  'a non-sensitive category is classified normal server-side'
);
select is(
  atum.promote_conformant_app_memory_entry(
    '38000000-0000-4000-8000-000000000001', current_setting('test.p4_owner')::uuid,
    'The user chose additional protection.', 'relationship', 'sensitive', 'user_stated',
    current_date, 'raised-sensitivity-key', 7
  ) #>> '{memory,sensitivity}',
  'sensitive',
  'an app can raise sensitivity above the category floor'
);
select is(
  (select source_date from atum.memory_entries where promotion_key = 'health-key'),
  date '2020-01-02',
  'source_date remains stored only as the app assertion'
);
select ok(
  (select created_at is not null from atum.memory_entries where promotion_key = 'health-key'),
  'created_at remains the server receipt timestamp'
);

select throws_ok(
  format(
    'select atum.promote_conformant_app_memory_entry(%L::uuid,%L::uuid,%L,%L,%L,%L,current_date,%L,%s)',
    '38000000-0000-4000-8000-000000000001', current_setting('test.p4_owner'),
    'Wrong protocol.', 'health', 'normal', 'inferred', 'wrong-protocol-key', 6
  ),
  '22023',
  'memory_protocol_version_mismatch',
  'a protocol-version mismatch is rejected'
);
select is(
  (select count(*)::integer from atum.memory_entries where promotion_key = 'wrong-protocol-key'),
  0,
  'a protocol mismatch writes no memory'
);

insert into atum.apps (id, slug, display_name, verification_tier)
values ('38000000-0000-4000-8000-000000000010', 'p4-other', 'P4 Other', 'verified');
insert into atum.app_versions (
  id, app_id, version, runtime_kind, protocol_version, config_digest,
  status, conformance_status, conformance_evidence_digest
) values (
  '38000000-0000-4000-8000-000000000011',
  '38000000-0000-4000-8000-000000000010',
  '1.0.0', 'internal', 7, repeat('b', 64), 'approved', 'passed', repeat('c', 64)
);
-- Manufacture a cross-app pin that the normal trust-state guard forbids, then
-- prove the memory authority independently rejects it. The SHARE locks in the
-- authority follow apps -> app_versions order; operators must repin in that
-- same order and in one transaction to avoid racing an in-flight write.
alter table atum.apps disable trigger apps_guard_trust_state;
update atum.apps
set active_version_id = '38000000-0000-4000-8000-000000000011'
where id = '38000000-0000-4000-8000-000000000001';
alter table atum.apps enable trigger apps_guard_trust_state;
select throws_ok(
  format(
    'select atum.promote_conformant_app_memory_entry(%L::uuid,%L::uuid,%L,%L,%L,%L,current_date,%L,%s)',
    '38000000-0000-4000-8000-000000000001', current_setting('test.p4_owner'),
    'Cross-app pin.', 'career', 'normal', 'inferred', 'cross-app-pin-key', 7
  ),
  '55000', 'memory_app_conformance_required',
  'a cross-app active-version pin cannot authorize a memory write'
);
select is(
  (select count(*)::integer from atum.memory_entries where promotion_key = 'cross-app-pin-key'),
  0,
  'a rejected cross-app pin writes no memory'
);
alter table atum.apps disable trigger apps_guard_trust_state;
update atum.apps
set active_version_id = '38000000-0000-4000-8000-000000000002'
where id = '38000000-0000-4000-8000-000000000001';
alter table atum.apps enable trigger apps_guard_trust_state;
select throws_ok(
  format(
    'select atum.promote_conformant_app_memory_entry(%L::uuid,%L::uuid,%L,%L,%L,%L,current_date,%L,%s)',
    '38000000-0000-4000-8000-000000000001', current_setting('test.p4_owner'),
    'Malformed sensitivity.', 'career', 'private', 'inferred', 'invalid-sensitivity-key', 7
  ),
  '22023',
  'invalid_memory_sensitivity',
  'a malformed sensitivity assertion is rejected instead of being lowered to normal'
);
select is(
  (select count(*)::integer from atum.memory_entries where promotion_key = 'invalid-sensitivity-key'),
  0,
  'an invalid sensitivity assertion writes no memory'
);
select throws_ok(
  format(
    'select atum.promote_conformant_app_memory_entry(%L::uuid,%L::uuid,%L,%L,%L,%L,current_date,%L,null)',
    '38000000-0000-4000-8000-000000000001', current_setting('test.p4_owner'),
    'Missing protocol.', 'health', 'normal', 'inferred', 'missing-protocol-key'
  ),
  '22023',
  'memory_protocol_version_mismatch',
  'an absent protocol version is rejected'
);

update atum.app_versions
set conformance_status = 'failed', conformance_evidence_digest = repeat('9', 64)
where id = '38000000-0000-4000-8000-000000000002';
select throws_ok(
  format(
    'select atum.promote_conformant_app_memory_entry(%L::uuid,%L::uuid,%L,%L,%L,%L,current_date,%L,%s)',
    '38000000-0000-4000-8000-000000000001', current_setting('test.p4_owner'),
    'Failed conformance.', 'career', 'normal', 'inferred', 'failed-conformance-key', 7
  ),
  '55000',
  'memory_app_conformance_required',
  'a failing active app version cannot write memory'
);
select is(
  (select count(*)::integer from atum.memory_entries where promotion_key = 'failed-conformance-key'),
  0,
  'failed conformance writes no memory'
);

-- Lifecycle guards normally prevent these inconsistent pins. Disable only the
-- row guard transactionally so this suite directly proves the memory function
-- itself checks both status branches; deleting either predicate must fail here.
alter table atum.app_versions disable trigger app_versions_guard;
update atum.app_versions
set conformance_status = 'passed', conformance_evidence_digest = repeat('a', 64),
    status = 'draft', approved_at = null, retired_at = null
where id = '38000000-0000-4000-8000-000000000002';
select throws_ok(
  format(
    'select atum.promote_conformant_app_memory_entry(%L::uuid,%L::uuid,%L,%L,%L,%L,current_date,%L,%s)',
    '38000000-0000-4000-8000-000000000001', current_setting('test.p4_owner'),
    'Draft version.', 'career', 'normal', 'inferred', 'draft-version-key', 7
  ),
  '55000', 'memory_app_conformance_required',
  'a draft active app version cannot write memory'
);
select is((select count(*)::integer from atum.memory_entries where promotion_key = 'draft-version-key'), 0,
  'draft version denial writes no memory');

update atum.app_versions set status = 'retired', retired_at = now()
where id = '38000000-0000-4000-8000-000000000002';
select throws_ok(
  format(
    'select atum.promote_conformant_app_memory_entry(%L::uuid,%L::uuid,%L,%L,%L,%L,current_date,%L,%s)',
    '38000000-0000-4000-8000-000000000001', current_setting('test.p4_owner'),
    'Retired version.', 'career', 'normal', 'inferred', 'retired-version-key', 7
  ),
  '55000', 'memory_app_conformance_required',
  'a retired active app version cannot write memory'
);
select is((select count(*)::integer from atum.memory_entries where promotion_key = 'retired-version-key'), 0,
  'retired version denial writes no memory');

update atum.app_versions set status = 'approved', approved_at = now(), retired_at = null
where id = '38000000-0000-4000-8000-000000000002';
alter table atum.app_versions enable trigger app_versions_guard;
update atum.apps set status = 'disabled', disabled_at = now(), disabled_reason = 'p4_test'
where id = '38000000-0000-4000-8000-000000000001';
select throws_ok(
  format(
    'select atum.promote_conformant_app_memory_entry(%L::uuid,%L::uuid,%L,%L,%L,%L,current_date,%L,%s)',
    '38000000-0000-4000-8000-000000000001', current_setting('test.p4_owner'),
    'Disabled app.', 'career', 'normal', 'inferred', 'disabled-app-key', 7
  ),
  '42501', 'unauthorized_memory_app',
  'a disabled app cannot write memory'
);
select is((select count(*)::integer from atum.memory_entries where promotion_key = 'disabled-app-key'), 0,
  'disabled app denial writes no memory');
select throws_ok(
  $$update atum.memory_entries
    set source_kind = 'inferred'
    where promotion_key = 'health-key'$$,
  '22023', 'memory provenance is immutable',
  'disabling a source app does not make historical provenance mutable'
);
select is(
  (select source_kind::text from atum.memory_entries where promotion_key = 'health-key'),
  'user_stated',
  'a rejected disabled-source provenance update leaves the stored provenance unchanged'
);
update atum.apps set status = 'active', disabled_at = null, disabled_reason = null
where id = '38000000-0000-4000-8000-000000000001';

select throws_ok(
  format(
    'select atum.promote_conformant_app_memory_entry(%L::uuid,%L::uuid,%L,%L,%L,%L,current_date,%L,%s)',
    '38000000-0000-4000-8000-000000000001', gen_random_uuid(),
    'Unbound subject.', 'career', 'normal', 'inferred', 'unbound-subject-key', 7
  ),
  '42501', 'memory_subject_not_bound',
  'the new authority refuses an unbound subject'
);

-- Andy is a shipped compatibility app with no active app-version pin in this
-- lineage. Absence is not conformance, so it must fail closed.
select set_config('test.p4_andy_conversation', atum.ensure_user_specialist_conversation(
  current_setting('test.p4_owner')::uuid, 'andy', 'Andy'
)::text, true);
select throws_ok(
  format(
    'select atum.promote_conformant_app_memory_entry(%L::uuid,%L::uuid,%L,%L,%L,%L,current_date,%L,%s)',
    '00000000-0000-4000-8000-000000000003', current_setting('test.p4_owner'),
    'Unpinned app write.', 'career', 'normal', 'inferred', 'null-pin-key', 0
  ),
  '55000', 'memory_app_conformance_required',
  'an active app with no version pin cannot write memory'
);
select is(
  (select count(*)::integer from atum.memory_entries where promotion_key = 'null-pin-key'),
  0,
  'absent conformance writes no memory'
);

update atum.app_versions
set conformance_status = 'passed', conformance_evidence_digest = repeat('a', 64)
where id = '38000000-0000-4000-8000-000000000002';
select is(
  atum.promote_conformant_app_memory_entry(
    '38000000-0000-4000-8000-000000000001', current_setting('test.p4_owner')::uuid,
    'Health entry supplied with a lower sensitivity.', 'health', 'normal', 'user_stated',
    date '2020-01-02', 'health-key', 7
  ) ->> 'state',
  'replayed',
  'a conformant exact replay remains idempotent after classification'
);
select is(
  (select sensitivity::text from atum.memory_entries where promotion_key = 'health-key'),
  'sensitive',
  'the stored entry remains above the sensitivity floor'
);

select * from finish();
rollback;
