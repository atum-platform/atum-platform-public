begin;

create extension if not exists pgtap with schema extensions;
select plan(17);

select ok(
  exists (
    select 1
    from pg_trigger
    where tgrelid = 'atum.apps'::regclass
      and tgname = 'apps_guard_identity'
      and not tgisinternal
  ),
  'app slug immutability trigger exists'
);
select ok(
  not has_function_privilege('anon', 'atum.guard_app_identity()', 'EXECUTE'),
  'anonymous callers cannot invoke the registry identity guard'
);
select ok(
  not has_function_privilege('authenticated', 'atum.guard_app_identity()', 'EXECUTE'),
  'authenticated callers cannot invoke the registry identity guard'
);

update atum.apps set display_name = 'Moon R0 probe' where slug = 'moon';
select is(
  (select display_name from atum.apps where slug = 'moon'),
  'Moon R0 probe',
  'non-identity registry metadata remains mutable'
);
select throws_ok(
  $$update atum.apps set slug = 'moon-renamed' where slug = 'moon'$$,
  '22023',
  'app_slug_is_immutable',
  'published app slugs cannot be changed'
);
select is(
  (select count(*)::integer from atum.apps where slug in ('troly', 'moon', 'andy', 'ben', 'taylor', 'legacy')),
  6,
  'canonical seed identities remain intact'
);

insert into atum.apps (slug, display_name, verification_tier, status)
values ('r0-probe', 'R0 Probe', 'unverified', 'disabled');
select is(
  (select display_name from atum.apps where slug = 'r0-probe'),
  'R0 Probe',
  'new registry identities can still be inserted'
);

select ok(
  not has_table_privilege('service_role', 'atum.apps', 'DELETE'),
  'runtime role cannot delete app identity history'
);
select ok(
  not has_table_privilege('service_role', 'atum.apps', 'TRUNCATE'),
  'runtime role cannot truncate the app registry'
);
select ok(has_table_privilege('service_role', 'atum.apps', 'SELECT'), 'runtime role retains registry reads');
select ok(has_table_privilege('service_role', 'atum.apps', 'INSERT'), 'runtime role retains registry inserts');
select ok(has_table_privilege('service_role', 'atum.apps', 'UPDATE'), 'runtime role retains registry updates');
select ok(not has_table_privilege('authenticated', 'atum.apps', 'SELECT'), 'authenticated users still cannot read registry trust metadata');
select ok(not has_table_privilege('anon', 'atum.apps', 'SELECT'), 'anonymous users still cannot read registry trust metadata');

insert into atum.app_service_credentials (
  id, app_id, direction, secret_hash, scopes
) values (
  '24000000-0000-4000-8000-000000000001',
  (select id from atum.apps where slug = 'r0-probe'),
  'app_to_platform',
  repeat('2', 64),
  array['messages.write']
);
insert into atum.app_versions (
  id, app_id, version, runtime_kind, config_digest,
  status, conformance_status, conformance_evidence_digest
) values (
  '24000000-0000-4000-8000-000000000004',
  (select id from atum.apps where slug = 'r0-probe'),
  'r0-test-only',
  'internal',
  repeat('5', 64),
  'approved',
  'passed',
  repeat('6', 64)
);
update atum.apps
set status = 'active',
    active_version_id = '24000000-0000-4000-8000-000000000004'
where slug = 'r0-probe';
select is(
  (select credential.app_id
   from atum.app_service_credentials credential
   where credential.id = '24000000-0000-4000-8000-000000000001'),
  (select app.id from atum.apps app where app.slug = 'r0-probe'),
  'non-slug registry updates preserve credential foreign keys'
);
select is(
  (select status from atum.apps where slug = 'r0-probe'),
  'active',
  'explicit lifecycle updates remain available after trust activation'
);

set local role service_role;
select throws_ok(
  $$delete from atum.apps where slug = 'r0-probe'$$,
  '42501',
  null,
  'runtime delete attempts fail at the privilege boundary'
);
reset role;

select * from finish();
rollback;
