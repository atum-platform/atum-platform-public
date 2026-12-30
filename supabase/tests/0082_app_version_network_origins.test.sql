begin;
create extension if not exists pgtap with schema extensions;
select plan(37);

-- ---------------------------------------------------------------------------
-- Fixtures: Moon with two approved versions and one never approved. Nothing
-- is active yet: a declaration is written before its version goes live.
-- ---------------------------------------------------------------------------
insert into atum.app_versions (
  id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
  manifest_digest, config_digest, status, conformance_status, conformance_evidence_digest
) values
  ('82000000-0000-4000-8000-000000000001', '00000000-0000-4000-8000-000000000002',
   '9.6.0-network-a', 'remote', 'https://moon.example', 0,
   repeat('a', 64), repeat('e', 64), 'approved', 'passed', repeat('c', 64)),
  ('82000000-0000-4000-8000-000000000002', '00000000-0000-4000-8000-000000000002',
   '9.6.1-network-b', 'remote', 'https://moon.example', 0,
   repeat('a', 64), repeat('e', 64), 'approved', 'passed', repeat('c', 64)),
  ('82000000-0000-4000-8000-000000000003', '00000000-0000-4000-8000-000000000002',
   '9.6.2-network-draft', 'remote', 'https://moon.example', 0,
   repeat('a', 64), repeat('e', 64), 'draft', 'untested', null);

-- ---------------------------------------------------------------------------
-- Registration
-- ---------------------------------------------------------------------------
select isnt(
  atum.register_app_version_network_origin(
    '00000000-0000-4000-8000-000000000002', '82000000-0000-4000-8000-000000000001',
    'https://data.example', array['connect']),
  null, 'an approved, not-yet-live version may declare a connect origin');

select throws_ok(
  $$select atum.register_app_version_network_origin(
      '00000000-0000-4000-8000-000000000002', '82000000-0000-4000-8000-000000000003',
      'https://data.example', array['connect'])$$,
  '22023', 'app_network_origin_requires_approved_version',
  'a version nobody approved cannot carry a grant');

select throws_ok(
  $$select atum.register_app_version_network_origin(
      '00000000-0000-4000-8000-000000000002', '82000000-0000-4000-8000-000000000001',
      'http://data.example', array['connect'])$$,
  '23514', null, 'http is not an origin an app view may reach');

select throws_ok(
  $$select atum.register_app_version_network_origin(
      '00000000-0000-4000-8000-000000000002', '82000000-0000-4000-8000-000000000001',
      'https://data.example/path', array['connect'])$$,
  '23514', null, 'an origin carries no path');

-- A trailing slash is what the launch grammar tolerates and `URL.origin` never
-- produces: a row like this would 503 the manifest for good.
select throws_ok(
  $$select atum.register_app_version_network_origin(
      '00000000-0000-4000-8000-000000000002', '82000000-0000-4000-8000-000000000001',
      'https://data.example/', array['connect'])$$,
  '23514', null, 'a trailing slash is not a canonical origin');

select throws_ok(
  format($$select atum.register_app_version_network_origin(
      '00000000-0000-4000-8000-000000000002', '82000000-0000-4000-8000-000000000001',
      'https://%s.example', array['connect'])$$, repeat('a', 64)),
  '23514', null, 'a label longer than DNS allows is refused');

select isnt(
  atum.register_app_version_network_origin(
    '00000000-0000-4000-8000-000000000002', '82000000-0000-4000-8000-000000000001',
    format('https://%s.example', repeat('a', 63)), array['connect']),
  null, 'a label at the DNS limit is accepted');

select throws_ok(
  $$select atum.register_app_version_network_origin(
      '00000000-0000-4000-8000-000000000002', '82000000-0000-4000-8000-000000000001',
      'https://other.example', array['script'])$$,
  '23514', null, 'a kind nobody implemented is refused, not ignored');

select throws_ok(
  $$select atum.register_app_version_network_origin(
      '00000000-0000-4000-8000-000000000002', '82000000-0000-4000-8000-000000000001',
      'https://other.example', array['connect', 'connect'])$$,
  '23514', null, 'one kind per row');

-- `array_length` answers NULL for an empty array, and a CHECK passes on NULL,
-- so cardinality is asserted explicitly.
select throws_ok(
  $$select atum.register_app_version_network_origin(
      '00000000-0000-4000-8000-000000000002', '82000000-0000-4000-8000-000000000001',
      'https://other.example', array[]::text[])$$,
  '23514', null, 'an empty kinds array is not a grant');

select throws_ok(
  $$select atum.register_app_version_network_origin(
      '00000000-0000-4000-8000-000000000002', '82000000-0000-4000-8000-000000000001',
      'https://other.example', array[array['connect']])$$,
  '23514', null, 'a nested kinds array is not a grant');

select throws_ok(
  $$select atum.register_app_version_network_origin(
      '00000000-0000-4000-8000-000000000002', '82000000-0000-4000-8000-000000000001',
      'https://data.example', array['connect'])$$,
  '23505', null, 'the same origin cannot be declared twice for one version');

-- ---------------------------------------------------------------------------
-- The cap
-- ---------------------------------------------------------------------------
-- Version B's declaration is written before anything activates it.
do $$
declare
  index integer;
begin
  for index in 3..8 loop
    perform atum.register_app_version_network_origin(
      '00000000-0000-4000-8000-000000000002', '82000000-0000-4000-8000-000000000002',
      'https://data' || index || '.example', array['connect']);
  end loop;
end $$;

select is(
  (select count(*)::int from atum.app_version_network_origins
    where app_version_id = '82000000-0000-4000-8000-000000000002'),
  6, 'six declared for the idle version');

do $$
declare
  index integer;
begin
  for index in 9..10 loop
    perform atum.register_app_version_network_origin(
      '00000000-0000-4000-8000-000000000002', '82000000-0000-4000-8000-000000000002',
      'https://data' || index || '.example', array['connect']);
  end loop;
end $$;

select throws_ok(
  $$select atum.register_app_version_network_origin(
      '00000000-0000-4000-8000-000000000002', '82000000-0000-4000-8000-000000000002',
      'https://ninth.example', array['connect'])$$,
  '22023', 'app_version_network_origin_limit',
  'a ninth origin is a review failure rather than a need');

-- ---------------------------------------------------------------------------
-- The set is frozen once its version is live, and rows never leave
-- ---------------------------------------------------------------------------
select throws_ok(
  $$update atum.app_version_network_origins set origin = 'https://widened.example'
     where app_version_id = '82000000-0000-4000-8000-000000000001'$$,
  '22023', 'app_version_network_origin_is_immutable',
  'a grant cannot be edited');

select throws_ok(
  $$update atum.app_version_network_origins set kinds = array['connect']
     where app_version_id = '82000000-0000-4000-8000-000000000001'$$,
  '22023', 'app_version_network_origin_is_immutable',
  'not even a no-op update is allowed');

select throws_ok(
  $$delete from atum.app_version_network_origins
     where app_version_id = '82000000-0000-4000-8000-000000000001'$$,
  '22023', 'app_version_network_origin_is_immutable',
  'a grant cannot be deleted and replaced');

update atum.apps
   set status = 'active', disabled_at = null, disabled_reason = null,
       active_version_id = '82000000-0000-4000-8000-000000000001'
 where id = '00000000-0000-4000-8000-000000000002';

select throws_ok(
  $$select atum.register_app_version_network_origin(
      '00000000-0000-4000-8000-000000000002', '82000000-0000-4000-8000-000000000001',
      'https://late.example', array['connect'])$$,
  '22023', 'app_version_network_origin_version_activated',
  'the set cannot grow under code that is already running');

-- Repin away, widen the old version, repin back: the sequence that makes
-- "frozen while active" useless. Activation is remembered, so it fails.
update atum.apps set active_version_id = '82000000-0000-4000-8000-000000000002'
 where id = '00000000-0000-4000-8000-000000000002';

select throws_ok(
  $$select atum.register_app_version_network_origin(
      '00000000-0000-4000-8000-000000000002', '82000000-0000-4000-8000-000000000001',
      'https://after-repin.example', array['connect'])$$,
  '22023', 'app_version_network_origin_version_activated',
  'a version that was ever live can never be widened again');

update atum.apps set active_version_id = '82000000-0000-4000-8000-000000000001'
 where id = '00000000-0000-4000-8000-000000000002';

select is(
  jsonb_array_length(atum.app_network_declaration('00000000-0000-4000-8000-000000000002') -> 'network_origins'),
  2, 'repinning back restores exactly the reach that version was reviewed with');

-- The activation fact must not live anywhere deletable. Removing the ledger
-- entry must not reopen widening.
delete from atum.app_trust_events
 where app_version_id = '82000000-0000-4000-8000-000000000001'
   and event_type = 'version_activated';

select throws_ok(
  $$select atum.register_app_version_network_origin(
      '00000000-0000-4000-8000-000000000002', '82000000-0000-4000-8000-000000000001',
      'https://after-ledger-delete.example', array['connect'])$$,
  '22023', 'app_version_network_origin_version_activated',
  'deleting the activation event does not reopen widening');

select throws_ok(
  $$update atum.app_versions set first_activated_at = null
     where id = '82000000-0000-4000-8000-000000000001'$$,
  '22023', 'app_version_first_activation_is_monotonic',
  'the activation stamp cannot be cleared');

select throws_ok(
  $$update atum.app_versions set first_activated_at = now() + interval '1 day'
     where id = '82000000-0000-4000-8000-000000000001'$$,
  '22023', 'app_version_first_activation_is_monotonic',
  'nor moved');

-- Preparing a *different* version after one is live stays possible: that is
-- the ordinary promotion flow.
insert into atum.app_versions (
  id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
  manifest_digest, config_digest, status, conformance_status, conformance_evidence_digest
) values (
  '82000000-0000-4000-8000-000000000004', '00000000-0000-4000-8000-000000000002',
  '9.6.3-network-next', 'remote', 'https://moon.example', 0,
  repeat('a', 64), repeat('e', 64), 'approved', 'passed', repeat('c', 64));

select isnt(
  atum.register_app_version_network_origin(
    '00000000-0000-4000-8000-000000000002', '82000000-0000-4000-8000-000000000004',
    'https://next.example', array['connect']),
  null, 'a version that has never been live may still be prepared while another is live');


-- ---------------------------------------------------------------------------
-- The declaration the manifest reads
-- ---------------------------------------------------------------------------
select is(
  atum.app_network_declaration('00000000-0000-4000-8000-000000000002') ->> 'app_version_id',
  '82000000-0000-4000-8000-000000000001',
  'the declaration names the version it was read from');

select is(
  jsonb_array_length(atum.app_network_declaration('00000000-0000-4000-8000-000000000002') -> 'network_origins'),
  2, 'the declaration is the pinned version''s, not every version''s');

select is(
  atum.app_network_declaration('00000000-0000-4000-8000-000000000002') -> 'network_origins' -> 0 ->> 'origin',
  format('https://%s.example', repeat('a', 63)), 'origins are ordered, so the manifest is stable');

select is(
  atum.app_network_declaration('00000000-0000-4000-8000-000000000002') -> 'network_origins' -> 0 -> 'kinds',
  '["connect"]'::jsonb, 'each entry carries its kinds');

update atum.apps set active_version_id = '82000000-0000-4000-8000-000000000002'
 where id = '00000000-0000-4000-8000-000000000002';

select is(
  jsonb_array_length(atum.app_network_declaration('00000000-0000-4000-8000-000000000002') -> 'network_origins'),
  8, 'a repin moves network reach with the version');

select is(
  atum.app_network_declaration('00000000-0000-4000-8000-000000000002') ->> 'app_version_id',
  '82000000-0000-4000-8000-000000000002', 'and the declaration names the new version');

update atum.apps
   set status = 'disabled', disabled_at = now(), disabled_reason = 'network declaration test'
 where id = '00000000-0000-4000-8000-000000000002';

select is(
  atum.app_network_declaration('00000000-0000-4000-8000-000000000002'),
  null, 'a disabled app declares nothing at all');

update atum.apps
   set status = 'active', disabled_at = null, disabled_reason = null
 where id = '00000000-0000-4000-8000-000000000002';

-- ---------------------------------------------------------------------------
-- Exposure: the whole matrix, not two cells of it
-- ---------------------------------------------------------------------------
select is(
  (select relrowsecurity from pg_class where oid = 'atum.app_version_network_origins'::regclass),
  true, 'row level security stays on');

select is(
  bool_or(has_table_privilege(role_name, 'atum.app_version_network_origins', privilege)),
  false,
  'no role reads or writes the table directly'
) from unnest(array['anon', 'authenticated', 'service_role',
                    'atum_lifecycle_signing_authority', 'atum_launch_signing_authority']) as role_name,
       unnest(array['select', 'insert', 'update', 'delete']) as privilege;

select is(
  bool_or(has_function_privilege(role_name, 'atum.register_app_version_network_origin(uuid, uuid, text, text[])', 'execute')),
  false,
  'registration is an operator action, not an application one'
) from unnest(array['anon', 'authenticated', 'service_role',
                    'atum_lifecycle_signing_authority', 'atum_launch_signing_authority']) as role_name;

select is(
  has_function_privilege('service_role', 'atum.app_network_declaration(uuid)', 'execute'),
  true, 'the shell reads the declaration through the function');

select is(
  bool_or(has_function_privilege(role_name, 'atum.app_network_declaration(uuid)', 'execute')),
  false,
  'and nobody else may read it'
) from unnest(array['anon', 'authenticated',
                    'atum_lifecycle_signing_authority', 'atum_launch_signing_authority']) as role_name;

select is(
  bool_or(has_function_privilege(role_name, 'atum_private.app_network_origin_valid(text)', 'execute')),
  false,
  'the grammar is private'
) from unnest(array['anon', 'authenticated', 'service_role',
                    'atum_lifecycle_signing_authority', 'atum_launch_signing_authority']) as role_name;

select * from finish();
rollback;
