-- 0688: null-safe operation match and explicit null-outcome rejection on
-- atum.google_connection_disconnect_finish(uuid,uuid,text) (body digest C).
-- Runnable unchanged on guard-only pre-0684 (/1) and post-0684 installations.
\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(29);

-- Isolated synthetic principals (no dependency on seeded or live owners).
select set_config('g.owner', atum.matrix_resolve_principal('https://guard688.invalid', 'GUARD688OWNER')->>'principal', true);
select set_config('g.empty', atum.matrix_resolve_principal('https://guard688.invalid', 'GUARD688EMPTY')->>'principal', true);
select set_config('g.erase', atum.matrix_resolve_principal('https://guard688.invalid', 'GUARD688ERASE')->>'principal', true);
select set_config('g.cipher1', 'v1.' || repeat('A', 16) || '.' || repeat('B', 22) || '.' || repeat('C', 32), true);
select set_config('g.cipher2', 'v1.' || repeat('D', 16) || '.' || repeat('E', 22) || '.' || repeat('F', 32), true);
select set_config('g.cipher3', 'v1.' || repeat('G', 16) || '.' || repeat('H', 22) || '.' || repeat('I', 32), true);

create function pg_temp.v1_scopes() returns text[] language sql immutable as $$
  select array[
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
  ]
$$;

create function pg_temp.err_detail(p_sql text) returns text language plpgsql as $$
declare
  v_state text;
  v_msg text;
  v_detail text;
begin
  execute p_sql;
  return 'no error';
exception when others then
  get stacked diagnostics v_state = RETURNED_SQLSTATE, v_msg = MESSAGE_TEXT, v_detail = PG_EXCEPTION_DETAIL;
  return v_state || '/' || v_msg || '/' || coalesce(v_detail, '');
end $$;

-- Opaque full-row digest (covers every column without logging protected values).
create function pg_temp.row_digest(p_owner uuid) returns text language sql as $$
  select md5(row_to_json(c)::text) from atum_private.google_connections c where owner = p_owner
$$;

create function pg_temp.connect_v1(p_owner uuid, p_n int, p_cipher text, p_sub text, p_email text) returns jsonb
language plpgsql as $$
declare
  v_op uuid := md5('guard688-op-' || p_n)::uuid;
  v_req uuid := md5('guard688-req-' || p_n)::uuid;
  v_hash text := repeat(md5('guard688-state-' || p_n), 2);
begin
  perform atum.google_connection_begin(p_owner, jsonb_build_object(
    'profile', 'atum.google-connection/1',
    'requestId', v_req,
    'operationId', v_op,
    'returnTo', 'desktop',
    'stateHash', v_hash,
    'verifierCiphertext', 'v1.' || repeat('v', 16) || '.' || repeat('w', 22) || '.' || repeat('x', 32),
    'keyVersion', 1
  ));
  perform atum.google_connection_callback_take(v_hash);
  return atum.google_connection_callback_finish(v_op, jsonb_build_object(
    'profile', 'atum.google-connection/1',
    'state', 'connected',
    'refreshCiphertext', p_cipher,
    'keyVersion', 1,
    'scopes', to_jsonb(pg_temp.v1_scopes()),
    'googleSub', p_sub,
    'googleEmail', p_email
  ));
end $$;

-- 1-3. Catalog digest C, security attributes, and service-only privileges.
select is(
  (select md5(prosrc) from pg_proc where oid = 'atum.google_connection_disconnect_finish(uuid,uuid,text)'::regprocedure),
  '6bbaca8861e2fea07557971baa83d393',
  'disconnect finish matches pinned body digest C'
);

select ok(
  (select prosecdef
      and exists(
        select 1 from unnest(coalesce(proconfig, '{}'::text[])) s
        where s in ('search_path=pg_catalog, pg_temp', 'search_path=pg_catalog,pg_temp')
      )
    from pg_proc
    where oid = 'atum.google_connection_disconnect_finish(uuid,uuid,text)'::regprocedure),
  'disconnect finish retains security definer and pinned search_path'
);

select ok(
  has_function_privilege('service_role', 'atum.google_connection_disconnect_finish(uuid,uuid,text)', 'EXECUTE')
    and not has_function_privilege('public', 'atum.google_connection_disconnect_finish(uuid,uuid,text)', 'EXECUTE')
    and not has_function_privilege('anon', 'atum.google_connection_disconnect_finish(uuid,uuid,text)', 'EXECUTE')
    and not has_function_privilege('authenticated', 'atum.google_connection_disconnect_finish(uuid,uuid,text)', 'EXECUTE')
    and not has_function_privilege('ledger_service', 'atum.google_connection_disconnect_finish(uuid,uuid,text)', 'EXECUTE')
    and not has_function_privilege('atum_drive_ingress', 'atum.google_connection_disconnect_finish(uuid,uuid,text)', 'EXECUTE')
    and not has_table_privilege('service_role', 'atum_private.google_connections', 'SELECT')
    and not has_table_privilege('service_role', 'atum_private.google_connections', 'UPDATE'),
  'disconnect finish is executable by service_role only and custody table stays private'
);

-- 4-9. Input validation, unknown owner, missing row, and ready-state refusals.
select is(
  pg_temp.err_detail($$select atum.google_connection_disconnect_finish(current_setting('g.owner')::uuid, null, 'confirmed')$$),
  'P0001/matrix_invalid/',
  'null p_operation raises matrix_invalid'
);

select is(
  pg_temp.err_detail($$select atum.google_connection_disconnect_finish(current_setting('g.owner')::uuid, gen_random_uuid(), null)$$),
  'P0001/matrix_invalid/',
  'null p_outcome raises matrix_invalid'
);

select is(
  pg_temp.err_detail($$select atum.google_connection_disconnect_finish(current_setting('g.owner')::uuid, gen_random_uuid(), 'bogus')$$),
  'P0001/matrix_invalid/',
  'invalid p_outcome raises matrix_invalid'
);

select is(
  pg_temp.err_detail($$select atum.google_connection_disconnect_finish(gen_random_uuid(), gen_random_uuid(), 'confirmed')$$),
  'P0001/matrix_denied/',
  'unknown owner raises matrix_denied'
);

select is(
  pg_temp.err_detail($$select atum.google_connection_disconnect_finish(current_setting('g.empty')::uuid, gen_random_uuid(), 'confirmed')$$),
  'PT409/matrix_conflict/request_conflict',
  'missing connection row refuses PT409 request_conflict'
);

-- Connect initial /1 grant (rev 1), check ready-state refusal, then disconnect and replace.
select pg_temp.connect_v1(current_setting('g.owner')::uuid, 1, current_setting('g.cipher1'), 'sub-guard688', 'guard688@example.test');
select set_config('g.ready_snap', pg_temp.row_digest(current_setting('g.owner')::uuid), true);

select ok(
  pg_temp.err_detail($$select atum.google_connection_disconnect_finish(current_setting('g.owner')::uuid, gen_random_uuid(), 'confirmed')$$)
    = 'PT409/matrix_conflict/request_conflict'
    and pg_temp.row_digest(current_setting('g.owner')::uuid) = current_setting('g.ready_snap'),
  'ready state refuses disconnect finish with PT409 request_conflict and preserves row'
);

-- 10-17. Core regression: late confirmed/unknown on parked replacement (attention + NULL disconnect_operation).
-- Obtain a real prior disconnect operation UUID (op1), confirm disconnect (rev 2), establish replacement /1
-- grant (rev 3, NULL disconnect_operation), then park replacement into attention(provider_unavailable).
select set_config(
  'g.op1',
  atum.google_connection_disconnect_begin(
    current_setting('g.owner')::uuid,
    jsonb_build_object('profile', 'atum.google-connection/1', 'requestId', md5('guard688-disc-1')::uuid, 'expectedRevision', 1)
  )->>'operationId',
  true
);
select atum.google_connection_disconnect_finish(current_setting('g.owner')::uuid, current_setting('g.op1')::uuid, 'confirmed');
select pg_temp.connect_v1(current_setting('g.owner')::uuid, 2, current_setting('g.cipher2'), 'sub-guard688', 'guard688@example.test');
select atum.google_connection_token_failed_if_current(current_setting('g.owner')::uuid, 3, current_setting('g.cipher2'));
select set_config('g.parked_snap', pg_temp.row_digest(current_setting('g.owner')::uuid), true);

select ok(
  exists(
    select 1 from atum_private.google_connections
    where owner = current_setting('g.owner')::uuid
      and revision = 3
      and state = 'attention'
      and reason = 'provider_unavailable'
      and disconnect_operation is null
      and disconnect_request is null
      and refresh_ciphertext = current_setting('g.cipher2')
      and key_version = 1
      and scopes = pg_temp.v1_scopes()
      and connected_at is not null
      and google_sub = 'sub-guard688'
      and google_email = 'guard688@example.test'
  ),
  'parked replacement fixture is in attention(provider_unavailable) with null disconnect identifiers'
);

select is(
  pg_temp.err_detail($$select atum.google_connection_disconnect_finish(current_setting('g.owner')::uuid, current_setting('g.op1')::uuid, 'confirmed')$$),
  'PT409/matrix_conflict/request_conflict',
  'late confirmed against parked replacement with null disconnect_operation refuses PT409 request_conflict'
);

select ok(
  pg_temp.row_digest(current_setting('g.owner')::uuid) = current_setting('g.parked_snap'),
  'late confirmed leaves complete parked replacement row byte-identical'
);

select is(
  pg_temp.err_detail($$select atum.google_connection_disconnect_finish(current_setting('g.owner')::uuid, current_setting('g.op1')::uuid, 'unknown')$$),
  'PT409/matrix_conflict/request_conflict',
  'late unknown against parked replacement with null disconnect_operation refuses PT409 request_conflict'
);

select ok(
  pg_temp.row_digest(current_setting('g.owner')::uuid) = current_setting('g.parked_snap'),
  'late unknown leaves complete parked replacement row byte-identical'
);

select ok(
  pg_temp.err_detail($$select atum.google_connection_disconnect_finish(current_setting('g.owner')::uuid, gen_random_uuid(), 'confirmed')$$)
    = 'PT409/matrix_conflict/request_conflict'
    and pg_temp.row_digest(current_setting('g.owner')::uuid) = current_setting('g.parked_snap'),
  'fabricated operation UUID against parked replacement refuses PT409 request_conflict and preserves row'
);

select ok(
  pg_temp.err_detail($$select atum.google_connection_disconnect_finish(current_setting('g.owner')::uuid, null, 'confirmed')$$)
    = 'P0001/matrix_invalid/'
    and pg_temp.row_digest(current_setting('g.owner')::uuid) = current_setting('g.parked_snap'),
  'both-null operation UUID on parked replacement raises matrix_invalid and preserves row'
);

select ok(
  pg_temp.err_detail($$select atum.google_connection_disconnect_finish(current_setting('g.owner')::uuid, current_setting('g.op1')::uuid, null)$$)
    = 'P0001/matrix_invalid/'
    and pg_temp.row_digest(current_setting('g.owner')::uuid) = current_setting('g.parked_snap'),
  'null outcome on parked replacement raises matrix_invalid and preserves row'
);

-- 18-25. Real service_role begin -> matching unknown retains -> matching confirmed clears -> replay refused.
select set_config('g.req2', md5('guard688-disc-2')::uuid::text, true);
set local role service_role;
select set_config(
  'g.op2',
  atum.google_connection_disconnect_begin(
    current_setting('g.owner')::uuid,
    jsonb_build_object('profile', 'atum.google-connection/1', 'requestId', current_setting('g.req2')::uuid, 'expectedRevision', 3)
  )->>'operationId',
  true
);
select ok(
  (select r->>'operationId' = current_setting('g.op2') and (r->>'revision')::bigint = 4
    from (select atum.google_connection_disconnect_begin(
      current_setting('g.owner')::uuid,
      jsonb_build_object('profile', 'atum.google-connection/1', 'requestId', current_setting('g.req2')::uuid, 'expectedRevision', 3)
    ) r) q),
  'idempotent service_role disconnect_begin returns same operationId and revision 4'
);
reset role;

select set_config('g.revoking_snap', pg_temp.row_digest(current_setting('g.owner')::uuid), true);

select ok(
  pg_temp.err_detail($$select atum.google_connection_disconnect_finish(current_setting('g.owner')::uuid, gen_random_uuid(), 'confirmed')$$)
    = 'PT409/matrix_conflict/request_conflict'
    and pg_temp.row_digest(current_setting('g.owner')::uuid) = current_setting('g.revoking_snap'),
  'mismatched non-null UUID during revoking refuses PT409 request_conflict and preserves row'
);

select ok(
  pg_temp.err_detail($$select atum.google_connection_disconnect_finish(current_setting('g.owner')::uuid, current_setting('g.op2')::uuid, null)$$)
    = 'P0001/matrix_invalid/'
    and pg_temp.row_digest(current_setting('g.owner')::uuid) = current_setting('g.revoking_snap'),
  'null outcome with matching operation during revoking raises matrix_invalid and preserves revoking state'
);

set local role service_role;
select ok(
  (select r->>'state' = 'attention' and r->>'reason' = 'revocation_unknown' and (r->>'revision')::bigint = 4
    from (select atum.google_connection_disconnect_finish(
      current_setting('g.owner')::uuid, current_setting('g.op2')::uuid, 'unknown'
    ) r) q),
  'matching unknown as service_role transitions revoking to attention(revocation_unknown)'
);
reset role;

select set_config('g.unknown_snap', pg_temp.row_digest(current_setting('g.owner')::uuid), true);

select ok(
  exists(
    select 1 from atum_private.google_connections
    where owner = current_setting('g.owner')::uuid
      and revision = 4
      and state = 'attention'
      and reason = 'revocation_unknown'
      and disconnect_operation = current_setting('g.op2')::uuid
      and disconnect_request = current_setting('g.req2')::uuid
      and refresh_ciphertext = current_setting('g.cipher2')
      and google_sub = 'sub-guard688'
      and google_email = 'guard688@example.test'
      and scopes = pg_temp.v1_scopes()
  ),
  'matching unknown retains operation, request, sealed credential, scopes, and pin'
);

select ok(
  pg_temp.err_detail($$select atum.google_connection_disconnect_finish(current_setting('g.owner')::uuid, gen_random_uuid(), 'confirmed')$$)
    = 'PT409/matrix_conflict/request_conflict'
    and pg_temp.row_digest(current_setting('g.owner')::uuid) = current_setting('g.unknown_snap'),
  'mismatched non-null UUID during attention(revocation_unknown) refuses PT409 request_conflict and preserves row'
);

set local role service_role;
select set_config(
  'g.cleared_status',
  atum.google_connection_disconnect_finish(
    current_setting('g.owner')::uuid, current_setting('g.op2')::uuid, 'confirmed'
  )::text,
  true
);
reset role;

select ok(
  (current_setting('g.cleared_status')::jsonb->>'state') = 'disconnected'
    and (current_setting('g.cleared_status')::jsonb->>'revision')::bigint = 4
    and exists(
      select 1 from atum_private.google_connections
      where owner = current_setting('g.owner')::uuid
        and revision = 4
        and state = 'disconnected'
        and refresh_ciphertext is null
        and key_version is null
        and cardinality(scopes) = 0
        and connected_at is null
        and reason is null
        and disconnect_operation is null
        and disconnect_request is null
        and google_sub is null
        and google_email is null
    ),
  'matching confirmed as service_role clears credential, scopes, pin, and disconnect identifiers while keeping revision 4'
);

select is(
  pg_temp.err_detail($$select atum.google_connection_disconnect_finish(current_setting('g.owner')::uuid, current_setting('g.op2')::uuid, 'confirmed')$$),
  'PT409/matrix_conflict/request_conflict',
  'replaying disconnect finish after confirmed disconnect refuses PT409 request_conflict'
);

-- 26-29. 0573 account deletion erasure path and deleting-owner denial outside erasure context.
select pg_temp.connect_v1(current_setting('g.erase')::uuid, 3, current_setting('g.cipher3'), 'sub-erase688', 'erase688@example.test');
select set_config('g.del_req', gen_random_uuid()::text, true);
insert into atum_private.account_deletion_requests(
  id, principal, idempotency_key, body_digest, recovery_bearer_hash,
  status_token_hash, mas_subject, completes_by, apple_code_presented
) values (
  current_setting('g.del_req')::uuid,
  current_setting('g.erase')::uuid,
  'erasure688',
  repeat('a', 64),
  encode(sha256('guard688-recovery-bearer'::bytea), 'hex'),
  repeat('c', 64),
  'GUARD688ERASE',
  clock_timestamp() + interval '29 days',
  false
);
update atum.principals set state = 'deleting' where id = current_setting('g.erase')::uuid;
select atum.account_deletion_confirm_lock(current_setting('g.del_req')::uuid, repeat('c', 64));
insert into atum_private.account_deletion_steps(request, system, ordinal, state)
  values (current_setting('g.del_req')::uuid, 'apple_and_google', 7, 'running');

set local role service_role;
select throws_ok(
  $$select atum.google_connection_disconnect_finish(current_setting('g.erase')::uuid, gen_random_uuid(), 'confirmed')$$,
  'P0001',
  'matrix_denied',
  'direct service_role disconnect finish on deleting owner outside erasure context raises matrix_denied'
);
reset role;

select set_config(
  'g.op3',
  atum_private.account_deletion_operator_google(current_setting('g.del_req')::uuid, 'ops.guard688.test')->>'operationId',
  true
);

select is(
  pg_temp.err_detail($$select atum_private.account_deletion_operator_google(current_setting('g.del_req')::uuid, 'ops.guard688.test', gen_random_uuid(), 'confirmed')$$),
  'PT409/matrix_conflict/request_conflict',
  'erasure operator disconnect finish with mismatched UUID refuses PT409 request_conflict'
);

-- Read the changed row in the next statement so the query sees the update.
select is(
  atum_private.account_deletion_operator_google(
    current_setting('g.del_req')::uuid, 'ops.guard688.test', current_setting('g.op3')::uuid, 'confirmed'
  )->>'state', 'disconnected',
  'matching erasure disconnect reports disconnected'
);
select ok(
    exists(
      select 1 from atum_private.google_connections
      where owner = current_setting('g.erase')::uuid
        and state = 'disconnected'
        and refresh_ciphertext is null
        and google_sub is null
        and google_email is null
        and cardinality(scopes) = 0
        and disconnect_operation is null
        and disconnect_request is null
    ),
  'matching erasure operator disconnect finish clears custody and pin on deleting owner'
);

select * from finish();
rollback;
