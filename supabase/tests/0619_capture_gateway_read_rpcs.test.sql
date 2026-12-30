\set ON_ERROR_STOP on
begin;
set local search_path = public, extensions;
select plan(34);

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text; v_detail text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state = returned_sqlstate, v_msg = message_text, v_detail = pg_exception_detail;
  return v_state || ':' || v_msg || coalesce(':' || nullif(v_detail, ''), '');
end $$;

create function pg_temp.intake_payload_0619(
  p_capture_id text,
  p_room_id text default '!voiceCapture0619:matrix.example',
  p_event_id text default '$evt0619'
) returns jsonb language sql as $$
  select jsonb_build_object(
    'v', 1,
    'captureId', p_capture_id,
    'roomId', p_room_id,
    'eventId', p_event_id,
    'startDeviceId', 'DEVICE0619',
    'media', jsonb_build_object(
      'mxc', 'mxc://matrix.example/ciphertext0619',
      'sha256', '//////////////////////////////////////////8',
      'bytes', 123456
    ),
    'durationMs', 12000,
    'recordedAt', '2026-12-01T07:32:05Z',
    'tz', 'Asia/Ho_Chi_Minh',
    'source', 'action_button',
    'locale', 'en',
    'routingConsent', 1
  )
$$;

-- ── 1. SECURITY DEFINER, search_path, privilege, and 0028/0057 invariants ───────────

select is((
  select count(*)::int
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'atum' and p.proname in (
    'capture_job_routing_context',
    'capture_due_deliveries',
    'capture_job_for_capture'
  )
), 3, 'all 3 0619 atum.capture_* gateway read RPCs exist');

select is((
  select count(*)::int
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'atum' and p.proname in (
    'capture_job_routing_context',
    'capture_due_deliveries',
    'capture_job_for_capture'
  )
    and not (
      p.prosecdef
      and p.proconfig @> array['search_path=pg_catalog, pg_temp']
      and has_function_privilege('service_role', p.oid, 'EXECUTE')
      and not has_function_privilege('public', p.oid, 'EXECUTE')
      and not has_function_privilege('anon', p.oid, 'EXECUTE')
      and not has_function_privilege('authenticated', p.oid, 'EXECUTE')
      and not has_function_privilege('ledger_service', p.oid, 'EXECUTE')
      and not has_function_privilege('atum_drive_ingress', p.oid, 'EXECUTE')
    )
), 0, 'every 0619 RPC is SECURITY DEFINER with fixed search_path and service_role-only EXECUTE');

select is((
  select count(*)::int
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'atum' and p.proname in (
    'capture_job_routing_context',
    'capture_due_deliveries',
    'capture_job_for_capture'
  )
    and (
      p.prosrc ~* '(sha224|sha256|sha384|sha512|md5|digest|hmac|encrypt|decrypt|crypt|gen_salt|pgp_[a-z_]*)\s*\('
      or p.prosrc ~* '(pgsodium|vault)\s*\.'
    )
), 0, 'no 0619 RPC trips 0028 or 0057 hashing/crypto guard scans');

-- ── 2. Fixtures: two owners, agent, controller, enrollment, lease ────────────────────

select set_config('r.owner1', atum.matrix_resolve_principal('https://capture0619.test', '01JDZ061900000000000000001')->>'principal', true);
select set_config('r.owner2', atum.matrix_resolve_principal('https://capture0619.test', '01JDZ061900000000000000002')->>'principal', true);

select set_config('r.agent1', atum.matrix_assign_agent(
  current_setting('r.owner1')::uuid, 'https://capture0619.test', '01JDZ0619000000000000000A1', '@raymond0619:matrix.example')::text, true);

update atum.assistants set display_name = 'Raymond'
where owner_principal = current_setting('r.owner1')::uuid and principal = current_setting('r.agent1')::uuid;

select atum_private.canonical_room_record(
  current_setting('r.owner1')::uuid, null, current_setting('r.agent1')::uuid, '!agentDM0619:matrix.example');

select atum.capture_register_room(current_setting('r.owner1')::uuid, '!voiceCapture0619:matrix.example');
select atum.capture_register_room(current_setting('r.owner2')::uuid, '!voiceCapture0619b:matrix.example');

select set_config('r.ctrl', '11111111-1111-4111-8111-111111110619', true);
select set_config('r.ctrl_digest', repeat('c', 64), true);
insert into atum_private.cloud_controllers (id, active, capacity)
values (current_setting('r.ctrl')::uuid, true, 4);
insert into atum_private.cloud_controller_credentials (controller, digest)
values (current_setting('r.ctrl')::uuid, current_setting('r.ctrl_digest'));

select set_config('r.exec1', '22222222-2222-4222-8222-222222220619', true);
select set_config('r.lease1', '33333333-3333-4333-8333-333333330619', true);
insert into atum.matrix_executors (id, owner, agent, kind, device, operation_id, state, expires_at)
values (
  current_setting('r.exec1')::uuid,
  current_setting('r.owner1')::uuid,
  current_setting('r.agent1')::uuid,
  'cloud',
  'EXEC_0619',
  '44444444-4444-4444-8444-444444440619'::uuid,
  'active',
  clock_timestamp() + interval '1 hour'
);
insert into atum_private.cloud_enrollments (
  owner, agent, kind, executor, controller, request_id, request_hash, disclosure_version, state, trust
) values (
  current_setting('r.owner1')::uuid,
  current_setting('r.agent1')::uuid,
  'cloud',
  current_setting('r.exec1')::uuid,
  current_setting('r.ctrl')::uuid,
  '55555555-5555-4555-8555-555555550619'::uuid,
  repeat('d', 64),
  1,
  'active',
  'trusted'
);
insert into atum_private.matrix_executor_leases (agent, owner, executor, device, acquired_at, expires_at, token)
values (
  current_setting('r.agent1')::uuid,
  current_setting('r.owner1')::uuid,
  current_setting('r.exec1')::uuid,
  'EXEC_0619',
  clock_timestamp(),
  clock_timestamp() + interval '10 minutes',
  current_setting('r.lease1')::uuid
);

-- Create job1 (delivering, due immediately) for owner1.
select set_config('r.cap1', 'a1111111-1111-4111-8111-111111110619', true);
select set_config('r.job1',
  (atum.capture_intake(
    current_setting('r.owner1')::uuid, 'DEVICE0619',
    pg_temp.intake_payload_0619(current_setting('r.cap1'), '!voiceCapture0619:matrix.example', '$evt1'),
    'kms-secret-envelope-never-expose-1', repeat('1', 64)
  )->'job'->>'jobId'), true);

select atum.capture_worker_claim(
  current_setting('r.ctrl')::uuid, current_setting('r.ctrl_digest'),
  current_setting('r.exec1')::uuid, repeat('2', 64), 300
);
select atum.capture_worker_submit_transcript(
  current_setting('r.ctrl')::uuid, current_setting('r.ctrl_digest'),
  current_setting('r.job1')::uuid, repeat('2', 64),
  jsonb_build_object(
    'text', 'Buy oat milk tomorrow',
    'language', 'en',
    'durationS', 2.5,
    'segments', jsonb_build_array(jsonb_build_object('start', 0, 'end', 2.5, 'text', 'Buy oat milk tomorrow', 'kept', true)),
    'model', 'medium'
  )
);
select atum.capture_route_apply(
  current_setting('r.job1')::uuid,
  '{"outcome":"deliver","route":"inbox","receiptCode":"R1"}'::jsonb
);

-- Create job2 (delivering, scheduled in the future -> NOT due) for owner1.
select set_config('r.cap2', 'a2222222-2222-4222-8222-222222220619', true);
select set_config('r.job2',
  (atum.capture_intake(
    current_setting('r.owner1')::uuid, 'DEVICE0619',
    pg_temp.intake_payload_0619(current_setting('r.cap2'), '!voiceCapture0619:matrix.example', '$evt2'),
    'kms-secret-envelope-never-expose-2', repeat('3', 64)
  )->'job'->>'jobId'), true);
select atum.capture_worker_claim(
  current_setting('r.ctrl')::uuid, current_setting('r.ctrl_digest'),
  current_setting('r.exec1')::uuid, repeat('4', 64), 300
);
select atum.capture_worker_submit_transcript(
  current_setting('r.ctrl')::uuid, current_setting('r.ctrl_digest'),
  current_setting('r.job2')::uuid, repeat('4', 64),
  jsonb_build_object('text', 'Future delivery note', 'language', 'en', 'durationS', 1.5, 'segments', '[]'::jsonb, 'model', 'medium')
);
select atum.capture_route_apply(
  current_setting('r.job2')::uuid,
  '{"outcome":"deliver","route":"inbox","receiptCode":"R1"}'::jsonb
);
select atum.capture_delivery_complete(
  current_setting('r.job2')::uuid,
  jsonb_build_object('action', 'retry', 'nextAttemptAt', to_char((clock_timestamp() + interval '30 minutes') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'))
);

-- Create job3 (delivering, due earlier than job1 -> ordering check) for owner1.
select set_config('r.cap3', 'a3333333-3333-4333-8333-333333330619', true);
select set_config('r.job3',
  (atum.capture_intake(
    current_setting('r.owner1')::uuid, 'DEVICE0619',
    pg_temp.intake_payload_0619(current_setting('r.cap3'), '!voiceCapture0619:matrix.example', '$evt3'),
    'kms-secret-envelope-never-expose-3', repeat('5', 64)
  )->'job'->>'jobId'), true);
select atum.capture_worker_claim(
  current_setting('r.ctrl')::uuid, current_setting('r.ctrl_digest'),
  current_setting('r.exec1')::uuid, repeat('6', 64), 300
);
select atum.capture_worker_submit_transcript(
  current_setting('r.ctrl')::uuid, current_setting('r.ctrl_digest'),
  current_setting('r.job3')::uuid, repeat('6', 64),
  jsonb_build_object('text', 'Earlier due note', 'language', 'en', 'durationS', 1.5, 'segments', '[]'::jsonb, 'model', 'medium')
);
select atum.capture_route_apply(
  current_setting('r.job3')::uuid,
  '{"outcome":"deliver","route":"drive","receiptCode":"R2"}'::jsonb
);
update atum_private.capture_jobs
set delivery_next_attempt_at = clock_timestamp() - interval '5 minutes'
where id = current_setting('r.job3')::uuid;

-- Create job4 (command state with dispatched occurrence, distinct captureId != jobId) for owner1.
select set_config('r.cap4', 'a4444444-4444-4444-8444-444444440619', true);
select set_config('r.job4',
  (atum.capture_intake(
    current_setting('r.owner1')::uuid, 'DEVICE0619',
    pg_temp.intake_payload_0619(current_setting('r.cap4'), '!voiceCapture0619:matrix.example', '$evt4'),
    'kms-secret-envelope-never-expose-4', repeat('7', 64)
  )->'job'->>'jobId'), true);
select atum.capture_worker_claim(
  current_setting('r.ctrl')::uuid, current_setting('r.ctrl_digest'),
  current_setting('r.exec1')::uuid, repeat('8', 64), 300
);
select atum.capture_worker_submit_transcript(
  current_setting('r.ctrl')::uuid, current_setting('r.ctrl_digest'),
  current_setting('r.job4')::uuid, repeat('8', 64),
  jsonb_build_object('text', 'Raymond, send the board update.', 'language', 'en', 'durationS', 2.0, 'segments', '[]'::jsonb, 'model', 'medium')
);
select atum.capture_route_apply(
  current_setting('r.job4')::uuid,
  '{"outcome":"needs_confirmation","candidateAgentUserIds":["@raymond0619:matrix.example"]}'::jsonb
);
select atum.capture_decide(
  current_setting('r.owner1')::uuid,
  current_setting('r.cap4')::uuid,
  jsonb_build_object(
    'action', 'send',
    'agentUserId', '@raymond0619:matrix.example',
    'transcriptSha256', atum_private.capture_hex_hash('Raymond, send the board update.')
  )
);

select set_config('r.disp4',
  atum.capture_command_dispatch(
    current_setting('r.ctrl')::uuid, current_setting('r.ctrl_digest'),
    current_setting('r.exec1')::uuid, current_setting('r.lease1')::uuid,
    current_setting('r.cap4')::uuid
  )::text, true);

with ins as (
  insert into atum_private.cloud_occurrences (
    owner, agent, executor, schedule_id, occurrence_at_ms, definition_digest,
    catchup_window_ms, room, state, lease_token, expires_at
  ) values (
    current_setting('r.owner1')::uuid,
    current_setting('r.agent1')::uuid,
    current_setting('r.exec1')::uuid,
    current_setting('r.disp4')::jsonb->>'scheduleId',
    (current_setting('r.disp4')::jsonb->>'occurrenceAt')::bigint,
    current_setting('r.disp4')::jsonb->>'definitionDigest',
    600000,
    current_setting('r.disp4')::jsonb->>'roomId',
    'dispatched',
    current_setting('r.lease1')::uuid,
    clock_timestamp() + interval '10 minutes'
  ) returning id
)
select set_config('r.occ4', id::text, true) from ins;

-- ── 3. Service-role execution + capture_job_routing_context ──────────────────────────

set local role service_role;

select ok(
  pg_temp.err($q$select 1 from atum_private.capture_jobs limit 1$q$) like '42501:%',
  'service_role has zero direct SELECT privilege on atum_private.capture_jobs');

select is(
  pg_temp.err($q$select atum.capture_job_routing_context(null::uuid)$q$),
  'PT400:capture_invalid_request',
  'capture_job_routing_context rejects null p_job_id with PT400');

select is(
  atum.capture_job_routing_context('99999999-9999-4999-8999-999999990619'::uuid),
  null,
  'capture_job_routing_context returns null for unknown job_id');

select set_config('r.ctx1',
  atum.capture_job_routing_context(current_setting('r.job1')::uuid)::text, true);

select is(
  current_setting('r.ctx1')::jsonb->>'jobId',
  current_setting('r.job1'),
  'capture_job_routing_context returns jobId under service_role');

select is(
  current_setting('r.ctx1')::jsonb->>'captureId',
  current_setting('r.cap1'),
  'capture_job_routing_context returns distinct captureId');

select ok(
  current_setting('r.ctx1')::jsonb->>'jobId' <> current_setting('r.ctx1')::jsonb->>'captureId',
  'routing context preserves distinct internal jobId != public captureId');

select is(
  current_setting('r.ctx1')::jsonb->>'state',
  'delivering',
  'capture_job_routing_context returns current state');

select is(
  current_setting('r.ctx1')::jsonb->>'transcript',
  'Buy oat milk tomorrow',
  'capture_job_routing_context returns transcript');

select is(
  jsonb_array_length(current_setting('r.ctx1')::jsonb->'transcriptSegments'),
  1,
  'capture_job_routing_context returns transcriptSegments array');

select is(
  current_setting('r.ctx1')::jsonb->>'deliveryReceiptCode',
  'R1',
  'capture_job_routing_context returns delivery metadata');

select ok(
  not (current_setting('r.ctx1')::jsonb ?| array['sealedKeyMaterial', 'sealed_key_material', 'leaseTokenDigest', 'lease_token_digest', 'intakeFingerprint', 'intake_fingerprint'])
  and position('kms-secret-envelope' in current_setting('r.ctx1')) = 0,
  'capture_job_routing_context never exposes sealed key material or secret columns');

-- ── 4. capture_due_deliveries ────────────────────────────────────────────────────────

select is(
  pg_temp.err($q$select atum.capture_due_deliveries(null::integer)$q$),
  'PT400:capture_invalid_request',
  'capture_due_deliveries rejects null limit with PT400');

select is(
  pg_temp.err($q$select atum.capture_due_deliveries(0)$q$),
  'PT400:capture_invalid_request',
  'capture_due_deliveries rejects limit 0 with PT400');

select is(
  pg_temp.err($q$select atum.capture_due_deliveries(201)$q$),
  'PT400:capture_invalid_request',
  'capture_due_deliveries rejects limit 201 with PT400');

select set_config('r.due', atum.capture_due_deliveries(20)::text, true);

select is(
  (select array_agg(elem->>'jobId' order by ord)
   from jsonb_array_elements(current_setting('r.due')::jsonb->'jobs') with ordinality as t(elem, ord)
   where elem->>'owner' = current_setting('r.owner1')),
  array[current_setting('r.job3'), current_setting('r.job1')],
  'capture_due_deliveries returns only due delivering jobs ordered by delivery_next_attempt_at asc');

select is(
  jsonb_array_length(atum.capture_due_deliveries(1)->'jobs'),
  1,
  'capture_due_deliveries honors p_limit cap');

select ok(
  position('kms-secret-envelope' in current_setting('r.due')) = 0
  and position('sealedKeyMaterial' in current_setting('r.due')) = 0
  and position('leaseTokenDigest' in current_setting('r.due')) = 0,
  'capture_due_deliveries never exposes sealed key material or secret columns');

-- ── 5. capture_job_for_capture & captureId != jobId resolution ───────────────────────

select is(
  pg_temp.err($q$select atum.capture_job_for_capture(null::uuid)$q$),
  'PT400:capture_invalid_request',
  'capture_job_for_capture rejects null p_capture_id with PT400');

select is(
  pg_temp.err(format($q$select atum.capture_job_for_capture(%L::uuid, %L::uuid, null::uuid)$q$,
    current_setting('r.cap4'), current_setting('r.ctrl'))),
  'PT400:capture_invalid_request',
  'capture_job_for_capture rejects controller without executor with PT400');

select is(
  pg_temp.err(format($q$select atum.capture_job_for_capture(%L::uuid, null::uuid, %L::uuid)$q$,
    current_setting('r.cap4'), current_setting('r.exec1'))),
  'PT400:capture_invalid_request',
  'capture_job_for_capture rejects executor without controller with PT400');

select is(
  atum.capture_job_for_capture('88888888-8888-4888-8888-888888880619'::uuid),
  null,
  'capture_job_for_capture returns null for unknown capture_id');

select set_config('r.for4',
  atum.capture_job_for_capture(current_setting('r.cap4')::uuid)::text, true);

select is(
  current_setting('r.for4')::jsonb->>'jobId',
  current_setting('r.job4'),
  'capture_job_for_capture(capture_id) resolves distinct internal jobId != captureId');

select is(
  current_setting('r.for4')::jsonb->'command'->>'occurrenceId',
  current_setting('r.occ4'),
  'capture_job_for_capture returns linked cloud_occurrences occurrenceId');

select ok(
  not (current_setting('r.for4')::jsonb ?| array['sealedKeyMaterial', 'leaseTokenDigest'])
  and position('kms-secret-envelope' in current_setting('r.for4')) = 0,
  'capture_job_for_capture never exposes secrets');

-- Verify 0617 capture_worker_instruction refuses raw captureId (PT404) but succeeds with resolved jobId.
select is(
  pg_temp.err(format(
    $q$select atum.capture_worker_instruction(%L::uuid, %L, %L::uuid, %L::uuid, %L::uuid)$q$,
    current_setting('r.ctrl'), current_setting('r.ctrl_digest'),
    current_setting('r.cap4'), current_setting('r.exec1'), current_setting('r.lease1')
  )),
  'PT404:capture_not_found',
  '0617 capture_worker_instruction rejects raw public captureId when captureId != jobId');

select is(
  atum.capture_worker_instruction(
    current_setting('r.ctrl')::uuid, current_setting('r.ctrl_digest'),
    (current_setting('r.for4')::jsonb->>'jobId')::uuid,
    current_setting('r.exec1')::uuid, current_setting('r.lease1')::uuid
  ),
  '{"text":"Raymond, send the board update.","recordedAt":"2026-12-01T07:32:05Z"}'::jsonb,
  '0617 capture_worker_instruction succeeds using internal jobId resolved by capture_job_for_capture');

-- Cross-owner capture_id collision: owner2 submits the exact same capture_id as owner1's job4.
reset role;
select set_config('r.job4_owner2',
  (atum.capture_intake(
    current_setting('r.owner2')::uuid, 'DEVICE0619',
    pg_temp.intake_payload_0619(current_setting('r.cap4'), '!voiceCapture0619b:matrix.example', '$evt4b'),
    'kms-secret-envelope-never-expose-4b', repeat('9', 64)
  )->'job'->>'jobId'), true);
set local role service_role;

select is(
  pg_temp.err(format($q$select atum.capture_job_for_capture(%L::uuid)$q$, current_setting('r.cap4'))),
  'PT409:capture_conflict',
  'unscoped capture_job_for_capture fails closed with PT409 capture_conflict on cross-owner captureId collision');

select is(
  atum.capture_job_for_capture(
    current_setting('r.cap4')::uuid,
    current_setting('r.ctrl')::uuid,
    current_setting('r.exec1')::uuid
  )->>'jobId',
  current_setting('r.job4'),
  'controller+executor-scoped capture_job_for_capture resolves owner1 jobId cleanly despite cross-owner collision');

select is(
  atum.capture_job_for_capture(
    current_setting('r.cap4')::uuid,
    current_setting('r.ctrl')::uuid,
    '77777777-7777-4777-8777-777777770619'::uuid
  ),
  null,
  'capture_job_for_capture returns null for unknown enrollment');

-- Verify 0617 capture_worker_agent_unavailable refuses raw captureId (PT404) but succeeds with resolved jobId.
select is(
  pg_temp.err(format(
    $q$select atum.capture_worker_agent_unavailable(%L::uuid, %L, %L::uuid, %L::uuid, %L::jsonb)$q$,
    current_setting('r.ctrl'), current_setting('r.ctrl_digest'),
    current_setting('r.exec1'), current_setting('r.cap4'),
    jsonb_build_object(
      'action', 'agent_unavailable',
      'occurrenceAt', (current_setting('r.disp4')::jsonb->>'occurrenceAt')::bigint,
      'agentUserId', '@raymond0619:matrix.example',
      'skipReason', 'unfunded'
    )::text
  )),
  'PT404:capture_not_found',
  '0617 capture_worker_agent_unavailable rejects raw public captureId when captureId != jobId');

select is(
  atum.capture_worker_agent_unavailable(
    current_setting('r.ctrl')::uuid, current_setting('r.ctrl_digest'),
    current_setting('r.exec1')::uuid,
    (atum.capture_job_for_capture(
      current_setting('r.cap4')::uuid,
      current_setting('r.ctrl')::uuid,
      current_setting('r.exec1')::uuid
    )->>'jobId')::uuid,
    jsonb_build_object(
      'action', 'agent_unavailable',
      'occurrenceAt', (current_setting('r.disp4')::jsonb->>'occurrenceAt')::bigint,
      'agentUserId', '@raymond0619:matrix.example',
      'skipReason', 'unfunded'
    )
  ),
  '{"state":"delivering"}'::jsonb,
  '0617 capture_worker_agent_unavailable succeeds using internal jobId resolved by capture_job_for_capture');

reset role;
select * from finish();
rollback;
