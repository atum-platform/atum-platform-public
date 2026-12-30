begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();

-- The Matrix boundary is service-only and its state is not browser-readable.
select ok((select relrowsecurity from pg_class where oid = 'atum.principals'::regclass),
  'principals have RLS enabled');
select ok((select relrowsecurity from pg_class where oid = 'atum.principal_identities'::regclass),
  'principal identities have RLS enabled');
select ok((select relrowsecurity from pg_class where oid = 'atum.matrix_agents'::regclass),
  'agent bindings have RLS enabled');
select ok((select relrowsecurity from pg_class where oid = 'atum.matrix_executors'::regclass),
  'executor state has RLS enabled');
select ok((select relrowsecurity from pg_class where oid = 'atum.matrix_invocations'::regclass),
  'invocation state has RLS enabled');

select ok(not has_table_privilege('anon', 'atum.principals', 'select')
  and not has_table_privilege('authenticated', 'atum.principals', 'select'),
  'untrusted callers cannot read principals');
select ok(not has_table_privilege('anon', 'atum.principal_identities', 'select')
  and not has_table_privilege('authenticated', 'atum.principal_identities', 'select'),
  'untrusted callers cannot read stable external identities');
select ok(not has_table_privilege('anon', 'atum.matrix_agents', 'select')
  and not has_table_privilege('authenticated', 'atum.matrix_agents', 'select'),
  'untrusted callers cannot read agent bindings');
select ok(not has_table_privilege('anon', 'atum.matrix_executors', 'select')
  and not has_table_privilege('authenticated', 'atum.matrix_executors', 'select'),
  'untrusted callers cannot read executor sessions');
select ok(not has_table_privilege('anon', 'atum.matrix_invocations', 'select')
  and not has_table_privilege('authenticated', 'atum.matrix_invocations', 'select'),
  'untrusted callers cannot read invocation records');

select ok(has_function_privilege('service_role', 'atum.matrix_resolve_principal(text,text)', 'execute')
  and has_function_privilege('service_role', 'atum.matrix_assign_agent(uuid,text,text,text)', 'execute')
  and has_function_privilege('service_role', 'atum.matrix_executor_begin(uuid,uuid,text)', 'execute')
  and has_function_privilege('service_role', 'atum.matrix_executor_finish(uuid,uuid,uuid,text,timestamptz)', 'execute')
  and has_function_privilege('service_role', 'atum.matrix_executor_revoked(uuid,uuid,text)', 'execute')
  and has_function_privilege('service_role', 'atum.matrix_invocation(uuid,jsonb)', 'execute'),
  'service_role has the Matrix RPC surface');
select ok(not has_function_privilege('anon', 'atum.matrix_invocation(uuid,jsonb)', 'execute')
  and not has_function_privilege('authenticated', 'atum.matrix_invocation(uuid,jsonb)', 'execute'),
  'untrusted callers cannot invoke Matrix authority');
set local role anon;
select throws_ok($$select atum.matrix_resolve_principal('https://issuer.example','anon')$$,
  '42501', 'permission denied for function matrix_resolve_principal', 'anon is denied before Matrix RPC validation');
reset role;
set local role authenticated;
select throws_ok($$select atum.matrix_resolve_principal('https://issuer.example','authenticated')$$,
  '42501', 'permission denied for function matrix_resolve_principal', 'authenticated is denied before Matrix RPC validation');
reset role;

-- A Matrix issuer+subject is a principal mapping, not an auth.users account.
select set_config('test.matrix_owner',
  (atum.matrix_resolve_principal('https://issuer.example', 'matrix-owner')->>'principal'), true);
select is(atum.matrix_resolve_principal('https://issuer.example', 'matrix-owner')->>'principal',
  current_setting('test.matrix_owner'), 'the same issuer and subject resolve to one stable principal');
select ok(not exists (
  select 1
  from pg_constraint c
  join pg_class target on target.oid = c.confrelid
  join pg_namespace target_schema on target_schema.oid = target.relnamespace
  where c.conrelid in ('atum.principals'::regclass, 'atum.principal_identities'::regclass,
    'atum.matrix_agents'::regclass, 'atum.matrix_executors'::regclass, 'atum.matrix_invocations'::regclass)
    and target_schema.nspname = 'auth'
), 'the Matrix authority tables have no foreign key into the auth catalog');
select is((select issuer || ':' || subject from atum.principal_identities
  where principal = current_setting('test.matrix_owner')::uuid),
  'https://issuer.example:matrix-owner', 'the exact issuer and subject are durable identity keys');
update atum.principals set state = 'suspended' where id = current_setting('test.matrix_owner')::uuid;
select throws_ok($$select atum.matrix_resolve_principal('https://issuer.example','matrix-owner')$$,
  'P0001', 'matrix_denied', 'a suspended Matrix principal cannot resolve');
update atum.principals set state = 'active' where id = current_setting('test.matrix_owner')::uuid;

-- Provisioning is exactly-once for an exact owner/MAS/Matrix tuple.
select set_config('test.matrix_agent', atum.matrix_assign_agent(current_setting('test.matrix_owner')::uuid,
  'https://issuer.example', 'mas-owner', '@atum:example.org')::text, true);
select is(atum.matrix_assign_agent(current_setting('test.matrix_owner')::uuid,
  'https://issuer.example', 'mas-owner', '@atum:example.org')::text,
  current_setting('test.matrix_agent'), 'exact agent assignment replays the original agent principal');
select is((select count(*) from atum.matrix_agents where owner = current_setting('test.matrix_owner')::uuid),
  1::bigint, 'one owner has exactly one Matrix agent assignment');
select throws_ok($$select atum.matrix_assign_agent(current_setting('test.matrix_owner')::uuid,
  'https://issuer.example','different-mas-owner','@atum:example.org')$$,
  'P0001', 'matrix_conflict', 'a changed MAS assignment cannot overwrite the exact binding');
select set_config('test.matrix_other_owner',
  (atum.matrix_resolve_principal('https://issuer.example', 'matrix-other-owner')->>'principal'), true);
select throws_ok($$select atum.matrix_assign_agent(current_setting('test.matrix_other_owner')::uuid,
  'https://issuer.example','mas-owner','@other:example.org')$$,
  '23505', null, 'the exact issuer and MAS user cannot be assigned to a second owner');

-- The first enrollment is a durable pending create. A concurrent/retried begin
-- does not mint another device or provider create operation.
select set_config('test.matrix_executor', '13200000-0000-4000-8000-000000000001', true);
select set_config('test.matrix_begin', atum.matrix_executor_begin(current_setting('test.matrix_owner')::uuid,
  current_setting('test.matrix_executor')::uuid, 'enroll')::text, true);
select is((current_setting('test.matrix_begin')::jsonb)->>'action', 'create', 'first enrollment requests one provider create');
select set_config('test.matrix_operation', (current_setting('test.matrix_begin')::jsonb)->>'operationId', true);
select set_config('test.matrix_device', (current_setting('test.matrix_begin')::jsonb)->>'deviceId', true);
select throws_ok($$select atum.matrix_executor_begin(current_setting('test.matrix_owner')::uuid,
  current_setting('test.matrix_executor')::uuid, 'enroll')$$,
  'P0001', 'matrix_pending', 'an unknown create outcome is not retried');
select is((atum.matrix_executor_begin(current_setting('test.matrix_owner')::uuid,
  current_setting('test.matrix_executor')::uuid, 'revoke')->>'action'), 'pending',
  'revoking an enrollment without a provider session remains pending');
select is(atum.matrix_executor_finish(current_setting('test.matrix_owner')::uuid,
  current_setting('test.matrix_executor')::uuid, current_setting('test.matrix_operation')::uuid,
  'LateSession132', clock_timestamp() + interval '1 hour'), false,
  'a late enrollment finish after cancellation never becomes active');
select is((select state from atum.matrix_executors where id = current_setting('test.matrix_executor')::uuid),
  'revoking', 'late enrollment state is retained for provider revocation');
select is((select session_id from atum.matrix_executors where id = current_setting('test.matrix_executor')::uuid),
  'LateSession132', 'the late provider session is retained for revocation');
select lives_ok($$select atum.matrix_executor_revoked(current_setting('test.matrix_owner')::uuid,
  current_setting('test.matrix_executor')::uuid, 'LateSession132')$$,
  'the cancelled late session can be marked revoked');
select is(atum.matrix_executor_finish(current_setting('test.matrix_owner')::uuid,
  current_setting('test.matrix_executor')::uuid, current_setting('test.matrix_operation')::uuid,
  'LateSession132', clock_timestamp() + interval '1 hour'), false,
  'a repeated late finish reports no active enrollment');
select is((select state from atum.matrix_executors where id = current_setting('test.matrix_executor')::uuid),
  'revoked', 'a late finish cannot reopen a revoked executor');
select throws_ok($$select atum.matrix_executor_begin(current_setting('test.matrix_owner')::uuid,
  current_setting('test.matrix_executor')::uuid, 'enroll')$$,
  'P0001', 'matrix_denied', 'a revoked tombstone prevents late enrollment resurrection without suggesting retry');

-- A successful enrollment may rotate, but preserves both the one executor device
-- and an equal provider session on a replayed finish.
select set_config('test.matrix_live_executor', '13200000-0000-4000-8000-000000000002', true);
select set_config('test.matrix_live_begin', atum.matrix_executor_begin(current_setting('test.matrix_owner')::uuid,
  current_setting('test.matrix_live_executor')::uuid, 'enroll')::text, true);
select set_config('test.matrix_live_operation', (current_setting('test.matrix_live_begin')::jsonb)->>'operationId', true);
select set_config('test.matrix_live_device', (current_setting('test.matrix_live_begin')::jsonb)->>'deviceId', true);
select is(atum.matrix_executor_finish(current_setting('test.matrix_owner')::uuid,
  current_setting('test.matrix_live_executor')::uuid, current_setting('test.matrix_live_operation')::uuid,
  'LiveSession132', clock_timestamp() + interval '1 hour'), true, 'an active enrollment finish succeeds');
select set_config('test.matrix_live_expiry', (select expires_at::text from atum.matrix_executors
  where id = current_setting('test.matrix_live_executor')::uuid), true);
select is(atum.matrix_executor_finish(current_setting('test.matrix_owner')::uuid,
  current_setting('test.matrix_live_executor')::uuid, current_setting('test.matrix_live_operation')::uuid,
  'LiveSession132', current_setting('test.matrix_live_expiry')::timestamptz), true,
  'the same active operation, session, and expiry replay idempotently');
select set_config('test.matrix_rotate', atum.matrix_executor_begin(current_setting('test.matrix_owner')::uuid,
  current_setting('test.matrix_live_executor')::uuid, 'enroll')::text, true);
select is((current_setting('test.matrix_rotate')::jsonb)->>'action', 'rotate', 'active enrollment begins a rotation');
select is((current_setting('test.matrix_rotate')::jsonb)->>'deviceId', current_setting('test.matrix_live_device'),
  'rotation retains the exact executor device');
select is(atum.matrix_executor_finish(current_setting('test.matrix_owner')::uuid,
  current_setting('test.matrix_live_executor')::uuid, (current_setting('test.matrix_rotate')::jsonb->>'operationId')::uuid,
  'LiveSession132', clock_timestamp() + interval '1 hour'), true,
  'same provider session finishes a rotation without changing session identity');

-- Claim/dispatch/complete/publish is an actor-bound fenced lifecycle.
select set_config('test.matrix_hash', repeat('a', 64), true);
select set_config('test.matrix_claim', atum.matrix_invocation(current_setting('test.matrix_owner')::uuid,
  jsonb_build_object('operation','claim','roomId','!room132:example.org','eventId','$event132',
    'requestHash',current_setting('test.matrix_hash'),'senderDevice','sender-132',
    'executorId',current_setting('test.matrix_live_executor')))::text, true);
select set_config('test.matrix_fence', (current_setting('test.matrix_claim')::jsonb)->>'invocationId', true);
select ok((current_setting('test.matrix_claim')::jsonb)->>'state' = 'claimed'
  and (current_setting('test.matrix_claim')::jsonb)->>'owner' = current_setting('test.matrix_owner')
  and (current_setting('test.matrix_claim')::jsonb)->>'agentPrincipal' = current_setting('test.matrix_agent')
  and (current_setting('test.matrix_claim')::jsonb)->>'agentDevice' = current_setting('test.matrix_live_device'),
  'claim binds the returned owner, agent, and executor device actors');
select throws_ok($$select atum.matrix_invocation(current_setting('test.matrix_owner')::uuid,
  jsonb_build_object('operation','dispatch','roomId','!room132:example.org','eventId','$event132',
    'requestHash',current_setting('test.matrix_hash'),'senderDevice','other-sender',
    'executorId',current_setting('test.matrix_live_executor'),'invocationId',current_setting('test.matrix_fence')))$$,
  'P0001', 'matrix_denied', 'a different sender device cannot dispatch a claimed invocation');
select is((atum.matrix_invocation(current_setting('test.matrix_owner')::uuid,
  jsonb_build_object('operation','dispatch','roomId','!room132:example.org','eventId','$event132',
    'requestHash',current_setting('test.matrix_hash'),'senderDevice','sender-132',
    'executorId',current_setting('test.matrix_live_executor'),'invocationId',current_setting('test.matrix_fence')))->>'state'),
  'dispatched', 'the exact claimed actors can dispatch once');
select throws_ok($$select atum.matrix_invocation(current_setting('test.matrix_owner')::uuid,
  jsonb_build_object('operation','dispatch','roomId','!room132:example.org','eventId','$event132',
    'requestHash',current_setting('test.matrix_hash'),'senderDevice','sender-132',
    'executorId',current_setting('test.matrix_live_executor'),'invocationId',current_setting('test.matrix_fence')))$$,
  'P0001', 'matrix_denied', 'a second dispatch is denied');
select set_config('test.matrix_complete', atum.matrix_invocation(current_setting('test.matrix_owner')::uuid,
  jsonb_build_object('operation','complete','roomId','!room132:example.org','eventId','$event132',
    'requestHash',current_setting('test.matrix_hash'),'senderDevice','sender-132',
    'executorId',current_setting('test.matrix_live_executor'),'invocationId',current_setting('test.matrix_fence')))::text, true);
select set_config('test.matrix_transaction', (current_setting('test.matrix_complete')::jsonb)->>'transactionId', true);
select is((atum.matrix_invocation(current_setting('test.matrix_owner')::uuid,
  jsonb_build_object('operation','complete','roomId','!room132:example.org','eventId','$event132',
    'requestHash',current_setting('test.matrix_hash'),'senderDevice','sender-132',
    'executorId',current_setting('test.matrix_live_executor'),'invocationId',current_setting('test.matrix_fence')))->>'transactionId'),
  current_setting('test.matrix_transaction'), 'idempotent completion retains its transaction id');
select throws_ok($$select atum.matrix_invocation(current_setting('test.matrix_owner')::uuid,
  jsonb_build_object('operation','published','roomId','!room132:example.org','eventId','$event132',
    'requestHash',current_setting('test.matrix_hash'),'senderDevice','wrong-publisher',
    'executorId',current_setting('test.matrix_live_executor'),'invocationId',current_setting('test.matrix_fence'),
    'publishedEvent','$published132'))$$,
  'P0001', 'matrix_denied', 'publication is bound to the claimed sender device');
select is((atum.matrix_invocation(current_setting('test.matrix_owner')::uuid,
  jsonb_build_object('operation','published','roomId','!room132:example.org','eventId','$event132',
    'requestHash',current_setting('test.matrix_hash'),'senderDevice','sender-132',
    'executorId',current_setting('test.matrix_live_executor'),'invocationId',current_setting('test.matrix_fence'),
    'publishedEvent','$published132'))->>'publishedEvent'), '$published132', 'the bound actor publishes once');
select throws_ok($$select atum.matrix_invocation(current_setting('test.matrix_owner')::uuid,
  jsonb_build_object('operation','published','roomId','!room132:example.org','eventId','$event132',
    'requestHash',current_setting('test.matrix_hash'),'senderDevice','sender-132',
    'executorId',current_setting('test.matrix_live_executor'),'invocationId',current_setting('test.matrix_fence'),
    'publishedEvent','$other-published132'))$$,
  'P0001', 'matrix_denied', 'a published Matrix event cannot be replaced');

-- An expired claimed invocation gets a new fence, but a dispatched invocation
-- cannot be replaced even when its claim lease later expires.
select set_config('test.matrix_expired', atum.matrix_invocation(current_setting('test.matrix_owner')::uuid,
  jsonb_build_object('operation','claim','roomId','!room132:example.org','eventId','$expired132',
    'requestHash',current_setting('test.matrix_hash'),'senderDevice','sender-expired',
    'executorId',current_setting('test.matrix_live_executor')))::text, true);
select set_config('test.matrix_stale_fence', (current_setting('test.matrix_expired')::jsonb)->>'invocationId', true);
update atum.matrix_invocations set expires_at = clock_timestamp() - interval '1 second'
  where room = '!room132:example.org' and event = '$expired132';
select set_config('test.matrix_refreshed', atum.matrix_invocation(current_setting('test.matrix_owner')::uuid,
  jsonb_build_object('operation','claim','roomId','!room132:example.org','eventId','$expired132',
    'requestHash',current_setting('test.matrix_hash'),'senderDevice','sender-expired',
    'executorId',current_setting('test.matrix_live_executor')))::text, true);
select set_config('test.matrix_fresh_fence', (current_setting('test.matrix_refreshed')::jsonb)->>'invocationId', true);
select isnt(current_setting('test.matrix_fresh_fence'), current_setting('test.matrix_stale_fence'),
  'an expired pre-dispatch claim is replaced with a fresh fence');
select throws_ok($$select atum.matrix_invocation(current_setting('test.matrix_owner')::uuid,
  jsonb_build_object('operation','dispatch','roomId','!room132:example.org','eventId','$expired132',
    'requestHash',current_setting('test.matrix_hash'),'senderDevice','sender-expired',
    'executorId',current_setting('test.matrix_live_executor'),'invocationId',current_setting('test.matrix_stale_fence')))$$,
  'P0001', 'matrix_denied', 'the stale pre-dispatch fence cannot dispatch');
select is((atum.matrix_invocation(current_setting('test.matrix_owner')::uuid,
  jsonb_build_object('operation','dispatch','roomId','!room132:example.org','eventId','$expired132',
    'requestHash',current_setting('test.matrix_hash'),'senderDevice','sender-expired',
    'executorId',current_setting('test.matrix_live_executor'),'invocationId',current_setting('test.matrix_fresh_fence')))->>'state'),
  'dispatched', 'the fresh fence dispatches');
update atum.matrix_invocations set expires_at = clock_timestamp() - interval '1 second'
  where room = '!room132:example.org' and event = '$expired132';
select is((atum.matrix_invocation(current_setting('test.matrix_owner')::uuid,
  jsonb_build_object('operation','claim','roomId','!room132:example.org','eventId','$expired132',
    'requestHash',current_setting('test.matrix_hash'),'senderDevice','sender-expired',
    'executorId',current_setting('test.matrix_live_executor')))->>'invocationId'), current_setting('test.matrix_fresh_fence'),
  'an expired dispatched invocation retains its original fence');

-- Current authorization is checked for every invocation operation.
update atum.principals set state = 'suspended' where id = current_setting('test.matrix_agent')::uuid;
select throws_ok($$select atum.matrix_invocation(current_setting('test.matrix_owner')::uuid,
  jsonb_build_object('operation','claim','roomId','!room132:example.org','eventId','$suspended-agent132',
    'requestHash',current_setting('test.matrix_hash'),'senderDevice','sender-132',
    'executorId',current_setting('test.matrix_live_executor')))$$,
  'P0001', 'matrix_denied', 'a suspended agent cannot claim an invocation');
update atum.principals set state = 'active' where id = current_setting('test.matrix_agent')::uuid;
update atum.principals set state = 'suspended' where id = current_setting('test.matrix_owner')::uuid;
select throws_ok($$select atum.matrix_invocation(current_setting('test.matrix_owner')::uuid,
  jsonb_build_object('operation','claim','roomId','!room132:example.org','eventId','$suspended-owner132',
    'requestHash',current_setting('test.matrix_hash'),'senderDevice','sender-132',
    'executorId',current_setting('test.matrix_live_executor')))$$,
  'P0001', 'matrix_denied', 'a suspended owner cannot claim an invocation');
update atum.principals set state = 'active' where id = current_setting('test.matrix_owner')::uuid;
select is((atum.matrix_executor_begin(current_setting('test.matrix_owner')::uuid,
  current_setting('test.matrix_live_executor')::uuid, 'revoke')->>'action'), 'revoke',
  'an active executor enters the provider revoke phase');
select throws_ok($$select atum.matrix_invocation(current_setting('test.matrix_owner')::uuid,
  jsonb_build_object('operation','claim','roomId','!room132:example.org','eventId','$revoked-executor132',
    'requestHash',current_setting('test.matrix_hash'),'senderDevice','sender-132',
    'executorId',current_setting('test.matrix_live_executor')))$$,
  'P0001', 'matrix_denied', 'a revoking executor cannot claim an invocation');

select throws_ok($$select atum.matrix_resolve_principal('https://issuer.example','mas-owner')$$,
  'P0001', 'matrix_denied', 'an assigned MAS agent cannot acquire a human principal');
select throws_ok($$select atum.matrix_assign_agent(current_setting('test.matrix_owner')::uuid,
  'https://issuer.example','matrix-owner','@human:example.org')$$,
  'P0001', 'matrix_denied', 'an existing human identity cannot be assigned as an agent');
select is((atum.matrix_executor_begin(current_setting('test.matrix_owner')::uuid,
  '13200000-0000-4000-8000-000000000099'::uuid, 'revoke')->>'action'), 'done',
  'DELETE before enrollment leaves a terminal tombstone');
select throws_ok($$select atum.matrix_executor_begin(current_setting('test.matrix_owner')::uuid,
  '13200000-0000-4000-8000-000000000099'::uuid, 'enroll')$$,
  'P0001', 'matrix_denied', 'a never-enrolled UUID cancelled by DELETE cannot later enroll');

select * from finish();
rollback;
