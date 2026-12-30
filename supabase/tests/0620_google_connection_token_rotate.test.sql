\set ON_ERROR_STOP on
begin;
set local search_path = public, extensions;
create extension if not exists pgtap with schema extensions;
select plan(24);

select set_config('r.owner', atum.matrix_resolve_principal('https://rotate.invalid', 'ROTATEOWNER')->>'principal', true);
select set_config('r.cipher1', 'v1.' || repeat('A', 16) || '.' || repeat('B', 22) || '.' || repeat('C', 32), true);
select set_config('r.cipher2', 'v1.' || repeat('D', 16) || '.' || repeat('E', 22) || '.' || repeat('F', 32), true);
select set_config('r.cipher3', 'v1.' || repeat('G', 16) || '.' || repeat('H', 22) || '.' || repeat('I', 32), true);

-- 1. Client-trust invariant: only service_role may execute both RPCs.
select ok(
  bool_and(
    has_function_privilege('service_role', sig, 'EXECUTE')
      and not has_function_privilege('public', sig, 'EXECUTE')
      and not has_function_privilege('anon', sig, 'EXECUTE')
      and not has_function_privilege('authenticated', sig, 'EXECUTE')
      and not has_function_privilege('ledger_service', sig, 'EXECUTE')
      and not has_function_privilege('atum_drive_ingress', sig, 'EXECUTE')
  ),
  'only service_role is granted execute on rotate and failed_if_current RPCs'
) from unnest(array[
  'atum.google_connection_token_rotate(uuid,bigint,text,text,integer)',
  'atum.google_connection_token_failed_if_current(uuid,bigint,text)'
]) sig;

insert into atum_private.google_connections(
  owner, revision, state, refresh_ciphertext, key_version, scopes, connected_at, updated_at
) values (
  current_setting('r.owner')::uuid,
  3,
  'ready',
  current_setting('r.cipher1'),
  1,
  array[
    'openid',
    'https://www.googleapis.com/auth/userinfo.email',
    'https://www.googleapis.com/auth/gmail.readonly',
    'https://www.googleapis.com/auth/gmail.send',
    'https://www.googleapis.com/auth/calendar.calendarlist.readonly',
    'https://www.googleapis.com/auth/calendar.events',
    'https://www.googleapis.com/auth/drive.readonly',
    'https://www.googleapis.com/auth/gmail.modify',
    'https://www.googleapis.com/auth/calendar',
    'https://www.googleapis.com/auth/drive',
    'https://www.googleapis.com/auth/contacts.readonly',
    'https://www.googleapis.com/auth/spreadsheets',
    'https://www.googleapis.com/auth/documents'
  ],
  now() - interval '1 hour',
  now() - interval '1 hour'
);

-- 2-3. Matching ready revision + expected ciphertext atomically rotates C1 -> C2 without bumping revision.
set local role service_role;
select is(
  atum.google_connection_token_rotate(
    current_setting('r.owner')::uuid, 3, current_setting('r.cipher1'), current_setting('r.cipher2'), 2
  ),
  true,
  'matching ready revision and ciphertext rotates C1 -> C2 and returns true'
);
reset role;

select ok(
  (select refresh_ciphertext = current_setting('r.cipher2')
      and key_version = 2
      and revision = 3
      and state = 'ready'
      and updated_at > connected_at
    from atum_private.google_connections
    where owner = current_setting('r.owner')::uuid),
  'rotation updates ciphertext, key_version and updated_at while preserving revision and ready state'
);

-- 4-5. Concurrent stale-credential rotation race: late rotate expecting C1 returns false and keeps C2.
set local role service_role;
select is(
  atum.google_connection_token_rotate(
    current_setting('r.owner')::uuid, 3, current_setting('r.cipher1'), current_setting('r.cipher3'), 3
  ),
  false,
  'late rotate against stale ciphertext C1 returns false'
);
reset role;

select ok(
  (select refresh_ciphertext = current_setting('r.cipher2') and key_version = 2 and state = 'ready'
    from atum_private.google_connections
    where owner = current_setting('r.owner')::uuid),
  'stale ciphertext rotate leaves C2 and ready state untouched'
);

-- 6-7. Concurrent stale-credential invalid_grant race: late failure on C1 returns false and connection STAYS ready with C2.
set local role service_role;
select is(
  atum.google_connection_token_failed_if_current(
    current_setting('r.owner')::uuid, 3, current_setting('r.cipher1')
  ),
  false,
  'late invalid_grant failure on stale ciphertext C1 returns false'
);
reset role;

select ok(
  (select refresh_ciphertext = current_setting('r.cipher2') and key_version = 2 and state = 'ready' and reason is null
    from atum_private.google_connections
    where owner = current_setting('r.owner')::uuid),
  'stale ciphertext failure leaves connection ready with C2'
);

-- 8-9. Stale/mismatched revision returns false for both rotate and failed_if_current even with current ciphertext C2.
set local role service_role;
select is(
  atum.google_connection_token_rotate(
    current_setting('r.owner')::uuid, 2, current_setting('r.cipher2'), current_setting('r.cipher3'), 3
  ),
  false,
  'stale revision returns false on rotate'
);
select is(
  atum.google_connection_token_failed_if_current(
    current_setting('r.owner')::uuid, 2, current_setting('r.cipher2')
  ),
  false,
  'stale revision returns false on failed_if_current'
);
reset role;

-- 10-11. Matching current (owner, revision, C2) on failed_if_current flips connection to attention.
set local role service_role;
select is(
  atum.google_connection_token_failed_if_current(
    current_setting('r.owner')::uuid, 3, current_setting('r.cipher2')
  ),
  true,
  'current ciphertext invalid_grant flips ready connection to attention'
);
reset role;

select ok(
  (select state = 'attention' and reason = 'provider_unavailable' and refresh_ciphertext = current_setting('r.cipher2')
    from atum_private.google_connections
    where owner = current_setting('r.owner')::uuid),
  'attention state and reason recorded while preserving ciphertext C2'
);

-- 12-14. Reverse-order concurrent race: if invalid_grant parked C2 in attention (provider_unavailable)
-- before a concurrent successful rotation of C2 -> C3 committed, failed_if_current is idempotently false,
-- rotate against stale C1 is false, and rotate against matching C2 rescues the row back to ready with C3!
set local role service_role;
select ok(
  not atum.google_connection_token_failed_if_current(
    current_setting('r.owner')::uuid, 3, current_setting('r.cipher2')
  ) and not atum.google_connection_token_rotate(
    current_setting('r.owner')::uuid, 3, current_setting('r.cipher1'), current_setting('r.cipher3'), 3
  ),
  'attention (provider_unavailable) refuses repeat failed_if_current and stale-ciphertext rotate'
);
select is(
  atum.google_connection_token_rotate(
    current_setting('r.owner')::uuid, 3, current_setting('r.cipher2'), current_setting('r.cipher3'), 3
  ),
  true,
  'concurrent valid rotation of C2 -> C3 rescues attention (provider_unavailable) back to ready'
);
reset role;

select ok(
  (select state = 'ready' and reason is null and refresh_ciphertext = current_setting('r.cipher3') and key_version = 3
    from atum_private.google_connections
    where owner = current_setting('r.owner')::uuid),
  'rescued rotation restores ready state, clears reason, and persists replacement ciphertext C3'
);

-- 15. Disconnect attention (revocation_unknown) MUST NEVER be rescued by rotate and refuses failed_if_current.
update atum_private.google_connections
  set state = 'attention',
      reason = 'revocation_unknown',
      disconnect_operation = gen_random_uuid(),
      disconnect_request = gen_random_uuid()
  where owner = current_setting('r.owner')::uuid;

set local role service_role;
select ok(
  not atum.google_connection_token_rotate(
    current_setting('r.owner')::uuid, 3, current_setting('r.cipher3'), current_setting('r.cipher1'), 4
  ) and not atum.google_connection_token_failed_if_current(
    current_setting('r.owner')::uuid, 3, current_setting('r.cipher3')
  ),
  'attention (revocation_unknown) refuses both rotate and failed_if_current'
);
reset role;

-- 16. Non-ready state (revoking) refuses both rotate and failed_if_current.
update atum_private.google_connections
  set state = 'revoking',
      reason = null,
      disconnect_operation = gen_random_uuid(),
      disconnect_request = gen_random_uuid()
  where owner = current_setting('r.owner')::uuid;

set local role service_role;
select ok(
  not atum.google_connection_token_rotate(
    current_setting('r.owner')::uuid, 3, current_setting('r.cipher3'), current_setting('r.cipher1'), 4
  ) and not atum.google_connection_token_failed_if_current(
    current_setting('r.owner')::uuid, 3, current_setting('r.cipher3')
  ),
  'revoking state refuses both rotate and failed_if_current'
);
reset role;

-- 17. Non-ready state (disconnected) refuses both rotate and failed_if_current.
update atum_private.google_connections
  set state = 'disconnected',
      refresh_ciphertext = null,
      key_version = null,
      scopes = '{}',
      connected_at = null,
      reason = null,
      disconnect_operation = null,
      disconnect_request = null,
      google_sub = null,
      google_email = null
  where owner = current_setting('r.owner')::uuid;

set local role service_role;
select ok(
  not atum.google_connection_token_rotate(
    current_setting('r.owner')::uuid, 3, current_setting('r.cipher3'), current_setting('r.cipher1'), 4
  ) and not atum.google_connection_token_failed_if_current(
    current_setting('r.owner')::uuid, 3, current_setting('r.cipher3')
  ),
  'disconnected state refuses both rotate and failed_if_current'
);
reset role;

-- 18-24. Input validation raises matrix_invalid on both RPCs.
set local role service_role;
select throws_ok(
  $$select atum.google_connection_token_rotate(current_setting('r.owner')::uuid, 3, 'plaintext-old', current_setting('r.cipher2'), 1)$$,
  'P0001',
  'matrix_invalid',
  'rotate rejects invalid expected ciphertext'
);
select throws_ok(
  $$select atum.google_connection_token_rotate(current_setting('r.owner')::uuid, 3, current_setting('r.cipher1'), 'plaintext-new', 1)$$,
  'P0001',
  'matrix_invalid',
  'rotate rejects invalid replacement ciphertext'
);
select throws_ok(
  $$select atum.google_connection_token_rotate(current_setting('r.owner')::uuid, 0, current_setting('r.cipher1'), current_setting('r.cipher2'), 1)$$,
  'P0001',
  'matrix_invalid',
  'rotate rejects revision < 1'
);
select throws_ok(
  $$select atum.google_connection_token_rotate(current_setting('r.owner')::uuid, 3, current_setting('r.cipher1'), current_setting('r.cipher2'), 0)$$,
  'P0001',
  'matrix_invalid',
  'rotate rejects key_version < 1'
);
select throws_ok(
  $$select atum.google_connection_token_failed_if_current(current_setting('r.owner')::uuid, 3, 'plaintext-old')$$,
  'P0001',
  'matrix_invalid',
  'failed_if_current rejects invalid expected ciphertext'
);
select throws_ok(
  $$select atum.google_connection_token_failed_if_current(current_setting('r.owner')::uuid, 0, current_setting('r.cipher1'))$$,
  'P0001',
  'matrix_invalid',
  'failed_if_current rejects revision < 1'
);
select throws_ok(
  $$select atum.google_connection_token_failed_if_current(gen_random_uuid(), 3, current_setting('r.cipher1'))$$,
  'P0001',
  'matrix_invalid',
  'failed_if_current rejects unknown owner principal'
);
reset role;

select * from finish();
rollback;
