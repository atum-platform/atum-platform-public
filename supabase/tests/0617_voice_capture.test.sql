\set ON_ERROR_STOP on
begin;
set local search_path = public, extensions;
select no_plan();

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text; v_detail text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state = returned_sqlstate, v_msg = message_text, v_detail = pg_exception_detail;
  return v_state || ':' || v_msg || coalesce(':' || nullif(v_detail, ''), '');
end $$;

create function pg_temp.intake_payload(
  p_capture_id text,
  p_room_id text default '!voiceCapture:matrix.example',
  p_event_id text default '$recordedEvent',
  p_start_device text default 'FIXTUREDEVICE',
  p_consent integer default 1
) returns jsonb language sql as $$
  select jsonb_build_object(
    'v', 1,
    'captureId', p_capture_id,
    'roomId', p_room_id,
    'eventId', p_event_id,
    'startDeviceId', p_start_device,
    'media', jsonb_build_object(
      'mxc', 'mxc://matrix.example/ciphertextId',
      'sha256', '//////////////////////////////////////////8',
      'bytes', 3712345
    ),
    'durationMs', 412000,
    'recordedAt', '2026-12-01T07:32:05Z',
    'tz', 'Asia/Ho_Chi_Minh',
    'source', 'control',
    'locale', 'vi',
    'routingConsent', p_consent
  )
$$;

-- ── 1. RLS, privilege, SECURITY DEFINER, search_path, and 0028/0057 invariants ───────

select is((
  select count(*)::int from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'atum_private'
    and c.relname in (
      'capture_rooms', 'capture_revision_counters', 'capture_jobs',
      'capture_grants', 'capture_commands', 'capture_agent_aliases'
    )
    and c.relrowsecurity
), 6, 'all 6 voice-capture tables live in atum_private with RLS enabled');

select is((
  select count(*)::int
  from unnest(array[
    'atum_private.capture_rooms',
    'atum_private.capture_revision_counters',
    'atum_private.capture_jobs',
    'atum_private.capture_grants',
    'atum_private.capture_commands',
    'atum_private.capture_agent_aliases'
  ]) t(rel),
  unnest(array['public', 'anon', 'authenticated', 'service_role', 'ledger_service', 'atum_drive_ingress']) r(rol),
  unnest(array['SELECT', 'INSERT', 'UPDATE', 'DELETE']) p(priv)
  where has_table_privilege(r.rol, t.rel, p.priv)
), 0, 'no role holds direct table privileges on any voice-capture table');

select is((
  select count(*)::int
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'atum' and p.proname in (
    'capture_cancel', 'capture_command_dispatch', 'capture_command_record_notice',
    'capture_commands_ready', 'capture_decide', 'capture_delivery_complete',
    'capture_intake', 'capture_jev_request_digest', 'capture_owner_agents_context',
    'capture_register_room', 'capture_revoke_grant', 'capture_route_apply',
    'capture_set_aliases', 'capture_status', 'capture_sweep',
    'capture_worker_agent_unavailable', 'capture_worker_claim', 'capture_worker_fail_media_mismatch',
    'capture_worker_instruction', 'capture_worker_release_key', 'capture_worker_renew_lease',
    'capture_worker_submit_transcript'
  )
), 22, 'all 22 atum.capture_* DA RPCs exist');

select is((
  select count(*)::int
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'atum' and p.proname in (
    'capture_cancel', 'capture_command_dispatch', 'capture_command_record_notice',
    'capture_commands_ready', 'capture_decide', 'capture_delivery_complete',
    'capture_intake', 'capture_jev_request_digest', 'capture_owner_agents_context',
    'capture_register_room', 'capture_revoke_grant', 'capture_route_apply',
    'capture_set_aliases', 'capture_status', 'capture_sweep',
    'capture_worker_agent_unavailable', 'capture_worker_claim', 'capture_worker_fail_media_mismatch',
    'capture_worker_instruction', 'capture_worker_release_key', 'capture_worker_renew_lease',
    'capture_worker_submit_transcript'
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
), 0, 'every atum.capture_* RPC is SECURITY DEFINER with fixed search_path and service_role-only EXECUTE');

select is((
  select count(*)::int
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'atum_private' and p.proname like 'capture_%'
    and (
      not (p.proconfig @> array['search_path=pg_catalog, pg_temp'])
      or has_function_privilege('public', p.oid, 'EXECUTE')
      or has_function_privilege('anon', p.oid, 'EXECUTE')
      or has_function_privilege('authenticated', p.oid, 'EXECUTE')
      or has_function_privilege('service_role', p.oid, 'EXECUTE')
      or has_function_privilege('ledger_service', p.oid, 'EXECUTE')
      or has_function_privilege('atum_drive_ingress', p.oid, 'EXECUTE')
    )
), 0, 'every atum_private.capture_* helper has fixed search_path and zero direct EXECUTE grants');

select is((
  select count(*)::int
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'atum' and p.proname like 'capture_%'
    and (
      p.prosrc ~* '(sha224|sha256|sha384|sha512|md5|digest|hmac|encrypt|decrypt|crypt|gen_salt|pgp_[a-z_]*)\s*\('
      or p.prosrc ~* '(pgsodium|vault)\s*\.'
    )
), 0, 'no atum.capture_* RPC trips 0028 or 0057 hashing/crypto guard scans');

-- ── 2. Golden vector & normalization parity with capture-v1 fixtures ─────────────────

select is(
  atum_private.capture_hex_hash('Raymond, ghi lại ý tưởng này.'),
  'b3c317e8253f2969995eaa07019b9a0a9e2a5804c94f3994a6fffe57fc009ac5',
  'capture_hex_hash matches capture-v1 UTF-8 transcript SHA-256 fixture');

select is(
  atum_private.capture_command_def_hash(
    '0b5e2c1a-5f49-4e91-b7c8-272d08125aa0'::uuid,
    '40b5e2c1-5f49-4e91-b7c8-272d08125aa4'::uuid,
    'b3c317e8253f2969995eaa07019b9a0a9e2a5804c94f3994a6fffe57fc009ac5'
  ),
  '9a7045337297198e6631b7357196a8cf8cd35d6c3d894e7fa12cf07bd215643e',
  'capture_command_def_hash matches capture-v1 NUL-joined definitionDigest golden vector');

select is(atum_private.capture_normalize_name('  Lưu   vào  Drive '), 'luu vao drive',
  'normalize strips Vietnamese diacritics and collapses whitespace');
select is(atum_private.capture_normalize_name('Đừng hủy'), 'dung huy',
  'normalize maps uppercase Đ/đ to d');

-- ── 3. Fixtures: owners (one with 2 agents, one zero-agent), controller, lease ───────

select set_config('c.owner1', atum.matrix_resolve_principal('https://capture.test', 'CAP-OWNER-1')->>'principal', true);
select set_config('c.owner2', atum.matrix_resolve_principal('https://capture.test', 'CAP-OWNER-2-ZERO-AGENTS')->>'principal', true);

select set_config('c.agent1', atum.matrix_assign_agent(
  current_setting('c.owner1')::uuid, 'https://capture.test', 'mas-raymond', '@raymond:matrix.example')::text, true);

update atum.assistants set display_name = 'Raymond'
where owner_principal = current_setting('c.owner1')::uuid and principal = current_setting('c.agent1')::uuid;

-- Second non-default agent for c.owner1 (matrix_assign_agent provisions only the default agent).
with p as (
  insert into atum.principals (kind) values ('agent') returning id
)
select set_config('c.agent2', id::text, true) from p;

insert into atum.matrix_agents (owner, principal, issuer, mas_user, matrix_user)
values (
  current_setting('c.owner1')::uuid,
  current_setting('c.agent2')::uuid,
  'https://capture.test',
  'mas-linh',
  '@linh:matrix.example'
);

insert into atum.assistants (owner_principal, principal, identity_id, display_name, is_default)
values (
  current_setting('c.owner1')::uuid,
  current_setting('c.agent2')::uuid,
  gen_random_uuid(),
  'Linh',
  false
);

select atum_private.canonical_room_record(
  current_setting('c.owner1')::uuid, null, current_setting('c.agent1')::uuid, '!agentDM:matrix.example');

select set_config('c.ctrl', gen_random_uuid()::text, true);
select set_config('c.ctrl_digest', repeat('a', 64), true);
insert into atum_private.cloud_controllers (id, active, capacity)
values (current_setting('c.ctrl')::uuid, true, 4);
insert into atum_private.cloud_controller_credentials (controller, digest)
values (current_setting('c.ctrl')::uuid, current_setting('c.ctrl_digest'));

select set_config('c.exec1', gen_random_uuid()::text, true);
select set_config('c.lease1', gen_random_uuid()::text, true);
insert into atum.matrix_executors (id, owner, agent, kind, device, operation_id, state, expires_at)
values (
  current_setting('c.exec1')::uuid,
  current_setting('c.owner1')::uuid,
  current_setting('c.agent1')::uuid,
  'cloud',
  'CAPTURE_EXEC_1',
  gen_random_uuid(),
  'active',
  clock_timestamp() + interval '1 hour'
);
insert into atum_private.cloud_enrollments (
  owner, agent, kind, executor, controller, request_id, request_hash, disclosure_version, state, trust
) values (
  current_setting('c.owner1')::uuid,
  current_setting('c.agent1')::uuid,
  'cloud',
  current_setting('c.exec1')::uuid,
  current_setting('c.ctrl')::uuid,
  gen_random_uuid(),
  repeat('b', 64),
  1,
  'active',
  'trusted'
);
insert into atum_private.matrix_executor_leases (agent, owner, executor, device, acquired_at, expires_at, token)
values (
  current_setting('c.agent1')::uuid,
  current_setting('c.owner1')::uuid,
  current_setting('c.exec1')::uuid,
  'CAPTURE_EXEC_1',
  clock_timestamp(),
  clock_timestamp() + interval '10 minutes',
  current_setting('c.lease1')::uuid
);

-- ── 4. Room registration, intake validation, idempotency, conflict, status cursor ────

select is(
  pg_temp.err(format(
    $q$select atum.capture_intake(%L::uuid, 'FIXTUREDEVICE', pg_temp.intake_payload('0b5e2c1a-5f49-4e91-b7c8-272d08125aa0'), 'sealed-v1', %L)$q$,
    current_setting('c.owner1'), repeat('1', 64)
  )),
  'PT403:capture_room_mismatch',
  'intake before room registration fails with PT403 capture_room_mismatch');

select is(
  pg_temp.err(format(
    $q$select atum.capture_intake(%L::uuid, 'FIXTUREDEVICE', pg_temp.intake_payload('0b5e2c1a-5f49-4e91-b7c8-272d08125aa0', '!voiceCapture:matrix.example', '$e1', 'FIXTUREDEVICE', 0), 'sealed-v1', %L)$q$,
    current_setting('c.owner1'), repeat('1', 64)
  )),
  'PT428:capture_consent_required',
  'routingConsent <> 1 fails with PT428 capture_consent_required before room mismatch');

select is(
  atum.capture_register_room(current_setting('c.owner1')::uuid, '!cRDqllroS8CY-p5JrGhehjf46o2m4rgW4RyUVJA79hY')->>'roomId',
  '!cRDqllroS8CY-p5JrGhehjf46o2m4rgW4RyUVJA79hY',
  'capture_register_room accepts opaque Matrix v12 room IDs');

select is(
  atum.capture_register_room(current_setting('c.owner1')::uuid, '!voiceCapture:matrix.example')->>'roomId',
  '!voiceCapture:matrix.example',
  'capture_register_room updates owner capture room');

select is(
  pg_temp.err(format(
    $q$select atum.capture_intake(%L::uuid, 'FIXTUREDEVICE',
      jsonb_set(pg_temp.intake_payload('0b5e2c1a-5f49-4e91-b7c8-272d08125aa0'), '{media,key}', '{"k":"secret"}'::jsonb),
      'sealed-v1', %L)$q$,
    current_setting('c.owner1'), repeat('1', 64)
  )),
  'PT400:capture_invalid_request',
  'intake rejects plaintext media.key in JSON payload');

select set_config('c.job1_resp',
  atum.capture_intake(
    current_setting('c.owner1')::uuid,
    'FIXTUREDEVICE',
    pg_temp.intake_payload('0b5e2c1a-5f49-4e91-b7c8-272d08125aa0'),
    'kms-sealed-envelope-1',
    repeat('1', 64)
  )::text, true);
select set_config('c.job1_id', current_setting('c.job1_resp')::jsonb->'job'->>'jobId', true);

select is(current_setting('c.job1_resp')::jsonb->'job'->>'state', 'received', 'intake creates job in received state');
select is(current_setting('c.job1_resp')::jsonb->'job'->>'postingDeviceId', 'FIXTUREDEVICE', 'intake pins postingDeviceId from verified device');
select is(current_setting('c.job1_resp')::jsonb->'job'->>'deviceBound', 'true', 'same startDeviceId sets deviceBound=true');
select is(current_setting('c.job1_resp')::jsonb->'job'->>'statusRevision', '1', 'first owner job starts at statusRevision=1');

-- Exact idempotent replay returns original job untouched.
select is(
  atum.capture_intake(
    current_setting('c.owner1')::uuid,
    'OTHERDEVICE',
    pg_temp.intake_payload('0b5e2c1a-5f49-4e91-b7c8-272d08125aa0'),
    'kms-sealed-envelope-ignored',
    repeat('1', 64)
  ),
  current_setting('c.job1_resp')::jsonb,
  'exact idempotent replay returns original job with original postingDeviceId and statusRevision');

-- Changed fingerprint conflicts with PT409 capture_conflict.
select is(
  pg_temp.err(format(
    $q$select atum.capture_intake(%L::uuid, 'FIXTUREDEVICE', pg_temp.intake_payload('0b5e2c1a-5f49-4e91-b7c8-272d08125aa0'), 'kms-sealed-2', %L)$q$,
    current_setting('c.owner1'), repeat('2', 64)
  )),
  'PT409:capture_conflict',
  'changed intake fingerprint on same (owner, captureId) fails with PT409 capture_conflict');

-- Same account, different submitting device => deviceBound=false, strictly increasing owner revision.
select set_config('c.job2_resp',
  atum.capture_intake(
    current_setting('c.owner1')::uuid,
    'OTHERDEVICE',
    pg_temp.intake_payload('1b5e2c1a-5f49-4e91-b7c8-272d08125aa1', '!voiceCapture:matrix.example', '$evt2', 'FIXTUREDEVICE'),
    'kms-sealed-envelope-2',
    repeat('3', 64)
  )::text, true);
select set_config('c.job2_id', current_setting('c.job2_resp')::jsonb->'job'->>'jobId', true);

select is(current_setting('c.job2_resp')::jsonb->'job'->>'deviceBound', 'false', 'different startDeviceId sets deviceBound=false');
select is(current_setting('c.job2_resp')::jsonb->'job'->>'statusRevision', '2', 'second job gets strictly increasing owner statusRevision=2');

select is(jsonb_array_length(atum.capture_status(current_setting('c.owner1')::uuid, 0)->'jobs'), 2,
  'capture_status(since=0) returns both jobs in ascending revision order');
select is((atum.capture_status(current_setting('c.owner1')::uuid, 1)->'jobs'->0->>'statusRevision')::int, 2,
  'capture_status(since=1) returns only jobs with statusRevision > 1');
select is(atum.capture_status(current_setting('c.owner2')::uuid, 0)->'jobs', '[]'::jsonb,
  'capture_status isolates owners strictly');

-- ── 5. Zero-agent owner global pool claim, key release, renew, media_mismatch, transcript ─

select atum.capture_register_room(current_setting('c.owner2')::uuid, '!zeroAgentRoom');
select set_config('c.job_zero_resp',
  atum.capture_intake(
    current_setting('c.owner2')::uuid,
    'IPHONE_ZERO',
    pg_temp.intake_payload('2b5e2c1a-5f49-4e91-b7c8-272d08125aa2', '!zeroAgentRoom', '$evtZero', 'IPHONE_ZERO'),
    'kms-sealed-zero',
    repeat('4', 64)
  )::text, true);
select set_config('c.job_zero_id', current_setting('c.job_zero_resp')::jsonb->'job'->>'jobId', true);

select is(
  pg_temp.err(format(
    $q$select atum.capture_worker_claim(%L::uuid, %L, %L::uuid, %L)$q$,
    current_setting('c.ctrl'), repeat('f', 64), current_setting('c.exec1'), repeat('c', 64)
  )),
  'PT403:capture_forbidden',
  'worker claim refuses invalid controller credential digest');

select set_config('c.claim1',
  atum.capture_worker_claim(current_setting('c.ctrl')::uuid, current_setting('c.ctrl_digest'), gen_random_uuid(), repeat('c', 64), 300)::text, true);
select is(current_setting('c.claim1')::jsonb->'job'->>'jobId', current_setting('c.job1_id'),
  'global pool claims oldest eligible job first');

select set_config('c.claim2',
  atum.capture_worker_claim(current_setting('c.ctrl')::uuid, current_setting('c.ctrl_digest'), gen_random_uuid(), repeat('d', 64), 300)::text, true);
select is(current_setting('c.claim2')::jsonb->'job'->>'jobId', current_setting('c.job2_id'),
  'global pool skips already-claimed job1 and claims job2');

select set_config('c.claim_zero',
  atum.capture_worker_claim(current_setting('c.ctrl')::uuid, current_setting('c.ctrl_digest'), gen_random_uuid(), repeat('e', 64), 300)::text, true);
select is(current_setting('c.claim_zero')::jsonb->'job'->>'jobId', current_setting('c.job_zero_id'),
  'global pool claims zero-agent owner job without agent enrollment');

select is(
  atum.capture_worker_claim(current_setting('c.ctrl')::uuid, current_setting('c.ctrl_digest'), gen_random_uuid(), repeat('f', 64), 300)->'job',
  'null'::jsonb,
  'claim returns job=null when pool has no eligible jobs');

-- Key release checks lease token digest.
select is(
  pg_temp.err(format(
    $q$select atum.capture_worker_release_key(%L::uuid, %L, %L::uuid, %L)$q$,
    current_setting('c.ctrl'), current_setting('c.ctrl_digest'), current_setting('c.job1_id'), repeat('9', 64)
  )),
  'PT409:capture_lease_lost',
  'key release rejects wrong lease token digest');

select is(
  atum.capture_worker_release_key(
    current_setting('c.ctrl')::uuid, current_setting('c.ctrl_digest'),
    current_setting('c.job1_id')::uuid, repeat('c', 64)
  )->>'sealedKeyMaterial',
  'kms-sealed-envelope-1',
  'key release returns sealedKeyMaterial for valid live lease');

select is(
  atum.capture_worker_renew_lease(
    current_setting('c.ctrl')::uuid, current_setting('c.ctrl_digest'),
    current_setting('c.job1_id')::uuid, repeat('c', 64), 300
  )->>'state',
  'transcribing',
  'worker can renew an active lease');

-- Media mismatch fails job and purges sealed key material.
select is(
  atum.capture_worker_fail_media_mismatch(
    current_setting('c.ctrl')::uuid, current_setting('c.ctrl_digest'),
    current_setting('c.job_zero_id')::uuid, repeat('e', 64)
  ),
  '{"state":"failed","reason":"media_mismatch"}'::jsonb,
  'worker media_mismatch transitions job to failed:media_mismatch');

select ok(
  (select sealed_key_material is null and purged_at is not null
   from atum_private.capture_grants where job_id = current_setting('c.job_zero_id')::uuid),
  'media_mismatch purges sealed key material immediately');

-- Submit transcripts on job1 and job2.
select set_config('c.tr1',
  atum.capture_worker_submit_transcript(
    current_setting('c.ctrl')::uuid, current_setting('c.ctrl_digest'),
    current_setting('c.job1_id')::uuid, repeat('c', 64),
    jsonb_build_object(
      'text', 'Raymond, ghi lại ý tưởng này.',
      'language', 'vi',
      'durationS', 412.0,
      'segments', jsonb_build_array(jsonb_build_object(
        'start', 0.0, 'end', 3.7, 'text', 'Raymond, ghi lại ý tưởng này.',
        'avgLogprob', -0.39, 'noSpeechProb', 0.05, 'compressionRatio', 1.4, 'kept', true
      )),
      'model', 'large-v3-turbo'
    )
  )::text, true);
select is(current_setting('c.tr1')::jsonb->>'state', 'routing', 'transcript submission transitions job1 to routing');
select is(current_setting('c.tr1')::jsonb->>'transcriptSha256',
  'b3c317e8253f2969995eaa07019b9a0a9e2a5804c94f3994a6fffe57fc009ac5',
  'transcript submission computes exact SHA-256');

select atum.capture_worker_submit_transcript(
  current_setting('c.ctrl')::uuid, current_setting('c.ctrl_digest'),
  current_setting('c.job2_id')::uuid, repeat('d', 64),
  jsonb_build_object('text', 'Raymond, book the dentist.', 'language', 'en', 'durationS', 5.0, 'segments', '[]'::jsonb, 'model', 'large-v3-turbo')
);

-- ── 6. Defense-in-depth: deviceBound=false cannot route hands-free; needs_confirmation ─

select is(
  pg_temp.err(format(
    $q$select atum.capture_route_apply(%L::uuid, '{"outcome":"command","agentUserId":"@raymond:matrix.example"}'::jsonb)$q$,
    current_setting('c.job2_id')
  )),
  'PT403:capture_forbidden',
  'server blocks hands-free command when deviceBound=false');

select set_config('c.conf_resp',
  atum.capture_route_apply(
    current_setting('c.job2_id')::uuid,
    '{"outcome":"needs_confirmation","candidateAgentUserIds":["@raymond:matrix.example"]}'::jsonb
  )::text, true);
select is(current_setting('c.conf_resp')::jsonb->'job'->>'state', 'needs_confirmation',
  'deviceBound=false job routes to needs_confirmation');

select is(
  pg_temp.err(format(
    $q$select atum.capture_decide(%L::uuid, '1b5e2c1a-5f49-4e91-b7c8-272d08125aa1'::uuid,
      jsonb_build_object('action', 'send', 'transcriptSha256', %L))$q$,
    current_setting('c.owner1'), repeat('0', 64)
  )),
  'PT409:capture_transcript_mismatch',
  'capture_decide rejects mismatched transcriptSha256');

select is(
  pg_temp.err(format(
    $q$select atum.capture_decide(%L::uuid, '1b5e2c1a-5f49-4e91-b7c8-272d08125aa1'::uuid,
      jsonb_build_object('action', 'send', 'agentUserId', '@linh:matrix.example',
        'transcriptSha256', atum_private.capture_hex_hash('Raymond, book the dentist.')))$q$,
    current_setting('c.owner1')
  )),
  'PT403:capture_forbidden',
  'capture_decide rejects agent outside proposed candidates');

select set_config('c.conf_send',
  atum.capture_decide(
    current_setting('c.owner1')::uuid,
    '1b5e2c1a-5f49-4e91-b7c8-272d08125aa1'::uuid,
    jsonb_build_object('action', 'send', 'transcriptSha256', atum_private.capture_hex_hash('Raymond, book the dentist.'))
  )::text, true);
select is(current_setting('c.conf_send')::jsonb->'job'->>'state', 'command',
  'capture_decide(send) with omitted agentUserId selects sole candidate');
select ok(
  (select dispatch_after = decided_at and notice_event is null and source = 'confirmed'
   from atum_private.capture_commands
   where owner = current_setting('c.owner1')::uuid and capture_id = '1b5e2c1a-5f49-4e91-b7c8-272d08125aa1'::uuid),
  'confirmed command sets dispatch_after = decided_at and no queued notice');

-- Idempotent replay of accepted send decision returns existing job.
select is(
  atum.capture_decide(
    current_setting('c.owner1')::uuid,
    '1b5e2c1a-5f49-4e91-b7c8-272d08125aa1'::uuid,
    jsonb_build_object('action', 'send', 'transcriptSha256', atum_private.capture_hex_hash('Raymond, book the dentist.'))
  )->'job'->>'statusRevision',
  current_setting('c.conf_send')::jsonb->'job'->>'statusRevision',
  'second identical capture_decide(send) replays existing decision');

-- ── 7. Hands-free 10 s window, cancel vs dispatch race, immutability, instruction, Stop ─

select atum.capture_route_apply(
  current_setting('c.job1_id')::uuid,
  '{"outcome":"command","agentUserId":"@raymond:matrix.example"}'::jsonb
);

select is(
  pg_temp.err(format(
    $q$select atum.capture_command_dispatch(%L::uuid, %L, %L::uuid, %L::uuid, '0b5e2c1a-5f49-4e91-b7c8-272d08125aa0'::uuid)$q$,
    current_setting('c.ctrl'), current_setting('c.ctrl_digest'), current_setting('c.exec1'), current_setting('c.lease1')
  )),
  'PT409:capture_decision_closed',
  'hands-free command cannot dispatch before queued notice is recorded');

select ok(
  jsonb_array_length(
    atum.capture_commands_ready(
      current_setting('c.ctrl')::uuid, current_setting('c.ctrl_digest'),
      current_setting('c.exec1')::uuid, current_setting('c.lease1')::uuid
    )->'commands'
  ) = 2,
  'capture_commands_ready returns both queued commands to active agent lease holder');

select is(
  pg_temp.err(format(
    $q$select atum.capture_commands_ready(%L::uuid, %L, %L::uuid, %L::uuid)$q$,
    current_setting('c.ctrl'), current_setting('c.ctrl_digest'), current_setting('c.exec1'), gen_random_uuid()
  )),
  'PT409:capture_lease_lost',
  'capture_commands_ready refuses stale lease token');

select set_config('c.notice1',
  atum.capture_command_record_notice(
    current_setting('c.ctrl')::uuid, current_setting('c.ctrl_digest'),
    current_setting('c.exec1')::uuid, current_setting('c.lease1')::uuid,
    '0b5e2c1a-5f49-4e91-b7c8-272d08125aa0'::uuid, '$queuedEvent1'
  )::text, true);
select is(current_setting('c.notice1')::jsonb->>'noticeEvent', '$queuedEvent1',
  'capture_command_record_notice records queued message eventId');
select ok(current_setting('c.notice1')::jsonb->>'dispatchAfter' is not null,
  'capture_command_record_notice sets 10 s dispatchAfter window');

select is(
  atum.capture_command_record_notice(
    current_setting('c.ctrl')::uuid, current_setting('c.ctrl_digest'),
    current_setting('c.exec1')::uuid, current_setting('c.lease1')::uuid,
    '0b5e2c1a-5f49-4e91-b7c8-272d08125aa0'::uuid, '$queuedEvent1'
  ),
  current_setting('c.notice1')::jsonb,
  'same notice eventId is idempotent');
select is(
  pg_temp.err(format(
    $q$select atum.capture_command_record_notice(%L::uuid, %L, %L::uuid, %L::uuid, '0b5e2c1a-5f49-4e91-b7c8-272d08125aa0'::uuid, '$otherNotice')$q$,
    current_setting('c.ctrl'), current_setting('c.ctrl_digest'), current_setting('c.exec1'), current_setting('c.lease1')
  )),
  'PT409:capture_conflict',
  'different notice eventId fails with PT409 capture_conflict');

select is(
  pg_temp.err(format(
    $q$select atum.capture_command_dispatch(%L::uuid, %L, %L::uuid, %L::uuid, '0b5e2c1a-5f49-4e91-b7c8-272d08125aa0'::uuid)$q$,
    current_setting('c.ctrl'), current_setting('c.ctrl_digest'), current_setting('c.exec1'), current_setting('c.lease1')
  )),
  'PT409:capture_decision_closed',
  'hands-free command cannot dispatch before 10 s window expires');

-- Cancel wins on job1 -> delivering R9, dispatch blocked afterwards.
select is(
  atum.capture_cancel(current_setting('c.owner1')::uuid, '0b5e2c1a-5f49-4e91-b7c8-272d08125aa0'::uuid),
  '{"state":"cancelled"}'::jsonb,
  'capture_cancel within 10 s window returns cancelled');
select is(
  atum.capture_cancel(current_setting('c.owner1')::uuid, '0b5e2c1a-5f49-4e91-b7c8-272d08125aa0'::uuid),
  '{"state":"cancelled"}'::jsonb,
  'second capture_cancel on cancelled command is idempotent');
select is(
  (select delivery_receipt_code from atum_private.capture_jobs where id = current_setting('c.job1_id')::uuid),
  'R9',
  'cancelled command routes transcript to Inbox with receipt R9');
select is(
  pg_temp.err(format(
    $q$select atum.capture_command_dispatch(%L::uuid, %L, %L::uuid, %L::uuid, '0b5e2c1a-5f49-4e91-b7c8-272d08125aa0'::uuid)$q$,
    current_setting('c.ctrl'), current_setting('c.ctrl_digest'), current_setting('c.exec1'), current_setting('c.lease1')
  )),
  'PT409:capture_decision_closed',
  'dispatch loses after cancel wins the atomic transition');

-- Complete R9 Inbox delivery on job1 -> done + key purged!
select set_config('c.done1',
  atum.capture_delivery_complete(
    current_setting('c.job1_id')::uuid,
    jsonb_build_object(
      'action', 'ack',
      'title', 'Ý tưởng',
      'path', 'Brain/0. Inbox/2026-12-01 1432 Voice – Ý tưởng [0b5e2c].md'
    )
  )::text, true);
select is(current_setting('c.done1')::jsonb->'job'->>'state', 'done', 'delivery ack marks job1 done');
select is(current_setting('c.done1')::jsonb->'job'->'receipt'->>'code', 'R9', 'delivery ack builds R9 CancelledReceipt');
select ok(not (current_setting('c.done1')::jsonb->'job' ? 'transcriptSha256'),
  'non-offer DoneJob omits transcriptSha256 per contract');
select ok(
  (select sealed_key_material is null and purged_at is not null
   from atum_private.capture_grants where job_id = current_setting('c.job1_id')::uuid),
  'terminal done delivery purges sealed key material');

-- Dispatch wins on confirmed job2 -> before occurrence claim, status stays 'queued'
-- and capture_commands_ready still returns it for crash recovery!
select set_config('c.disp2',
  atum.capture_command_dispatch(
    current_setting('c.ctrl')::uuid, current_setting('c.ctrl_digest'),
    current_setting('c.exec1')::uuid, current_setting('c.lease1')::uuid,
    '1b5e2c1a-5f49-4e91-b7c8-272d08125aa1'::uuid
  )::text, true);
select is(current_setting('c.disp2')::jsonb->>'scheduleId', 'capture-1b5e2c1a-5f49-4e91-b7c8-272d08125aa1',
  'dispatch returns scheduleId, occurrenceAt, roomId, definitionDigest');
select is(
  atum.capture_command_dispatch(
    current_setting('c.ctrl')::uuid, current_setting('c.ctrl_digest'),
    current_setting('c.exec1')::uuid, current_setting('c.lease1')::uuid,
    '1b5e2c1a-5f49-4e91-b7c8-272d08125aa1'::uuid
  ),
  current_setting('c.disp2')::jsonb,
  'duplicate dispatch returns identical occurrence key');

select is(
  (select j->'command'->>'state' from jsonb_array_elements(atum.capture_status(current_setting('c.owner1')::uuid, 0)->'jobs') j
   where j->>'jobId' = current_setting('c.job2_id')),
  'queued',
  'P1-1: dispatching command with occurrence_id IS NULL still projects state=queued until occurrence is claimed');

select ok(
  exists(
    select 1 from jsonb_array_elements(
      atum.capture_commands_ready(
        current_setting('c.ctrl')::uuid, current_setting('c.ctrl_digest'),
        current_setting('c.exec1')::uuid, current_setting('c.lease1')::uuid
      )->'commands'
    ) cmd
    where cmd->>'captureId' = '1b5e2c1a-5f49-4e91-b7c8-272d08125aa1'
  ),
  'P1-1: capture_commands_ready returns unlinked dispatching command for controller crash recovery');

-- Immutability trigger rejects direct tampering on capture_commands.
select is(
  pg_temp.err($q$update atum_private.capture_commands set state = 'queued' where capture_id = '1b5e2c1a-5f49-4e91-b7c8-272d08125aa1'::uuid$q$),
  '22023:capture_command_state_terminal',
  'immutability trigger forbids regressing dispatching command to queued');
select is(
  pg_temp.err($q$update atum_private.capture_commands set occurrence_at_ms = 1 where capture_id = '1b5e2c1a-5f49-4e91-b7c8-272d08125aa1'::uuid$q$),
  '22023:capture_command_immutable',
  'immutability trigger forbids altering immutable occurrence_at_ms');

-- Insert occurrence row and verify trigger links occurrence_id, bumps status_revision,
-- removes command from capture_commands_ready, and projects state=dispatched.
select set_config('c.rev_before_occ',
  (select status_revision::text from atum_private.capture_jobs where id = current_setting('c.job2_id')::uuid), true);

with ins as (
  insert into atum_private.cloud_occurrences (
    owner, agent, executor, schedule_id, occurrence_at_ms, definition_digest,
    catchup_window_ms, room, state, lease_token, expires_at
  ) values (
    current_setting('c.owner1')::uuid,
    current_setting('c.agent1')::uuid,
    current_setting('c.exec1')::uuid,
    current_setting('c.disp2')::jsonb->>'scheduleId',
    (current_setting('c.disp2')::jsonb->>'occurrenceAt')::bigint,
    current_setting('c.disp2')::jsonb->>'definitionDigest',
    600000,
    current_setting('c.disp2')::jsonb->>'roomId',
    'dispatched',
    current_setting('c.lease1')::uuid,
    clock_timestamp() + interval '10 minutes'
  ) returning id
)
select set_config('c.occ2', id::text, true) from ins;

select is(
  (select occurrence_id::text from atum_private.capture_commands where capture_id = '1b5e2c1a-5f49-4e91-b7c8-272d08125aa1'::uuid),
  current_setting('c.occ2'),
  'P1-1: cloud_occurrences insert trigger links capture_commands.occurrence_id');

select is(
  (select j->'command'->>'state' from jsonb_array_elements(atum.capture_status(current_setting('c.owner1')::uuid, 0)->'jobs') j
   where j->>'jobId' = current_setting('c.job2_id')),
  'dispatched',
  'P1-1: capture_status projects state=dispatched once occurrence exists');

select ok(
  not exists(
    select 1 from jsonb_array_elements(
      atum.capture_commands_ready(
        current_setting('c.ctrl')::uuid, current_setting('c.ctrl_digest'),
        current_setting('c.exec1')::uuid, current_setting('c.lease1')::uuid
      )->'commands'
    ) cmd
    where cmd->>'captureId' = '1b5e2c1a-5f49-4e91-b7c8-272d08125aa1'
  ),
  'P1-1: capture_commands_ready stops returning command once occurrence is claimed');

select ok(
  (select status_revision > current_setting('c.rev_before_occ')::bigint
   from atum_private.capture_jobs where id = current_setting('c.job2_id')::uuid),
  'cloud_occurrences insert trigger advances capture job statusRevision');

select is(
  atum.capture_worker_instruction(
    current_setting('c.ctrl')::uuid, current_setting('c.ctrl_digest'),
    current_setting('c.job2_id')::uuid, current_setting('c.exec1')::uuid, current_setting('c.lease1')::uuid
  ),
  '{"text":"Raymond, book the dentist.","recordedAt":"2026-12-01T07:32:05Z"}'::jsonb,
  'capture_worker_instruction returns WorkerInstruction for live dispatched occurrence');

-- Cancel after dispatch returns stop_requested and records stop in cloud_turn_stops!
select is(
  atum.capture_cancel(current_setting('c.owner1')::uuid, '1b5e2c1a-5f49-4e91-b7c8-272d08125aa1'::uuid),
  '{"state":"stop_requested"}'::jsonb,
  'capture_cancel after dispatch returns stop_requested');

select ok(
  exists(
    select 1 from atum_private.cloud_turn_stops
    where owner = current_setting('c.owner1')::uuid
      and agent = current_setting('c.agent1')::uuid
      and room = '!agentDM:matrix.example'
      and event = '$atum-occurrence-' || current_setting('c.occ2')
  ),
  'post-dispatch cancel writes into existing DA cloud_turn_stops via cloud_stop_turn');

select is(
  pg_temp.err(format(
    $q$select atum.capture_worker_instruction(%L::uuid, %L, %L::uuid, %L::uuid, %L::uuid)$q$,
    current_setting('c.ctrl'), current_setting('c.ctrl_digest'),
    current_setting('c.job2_id'), current_setting('c.exec1'), current_setting('c.lease1')
  )),
  'PT409:capture_decision_closed',
  'capture_worker_instruction refuses instruction after Stop is recorded');

-- Occurrence completes with published_event -> status projects reply_published and purges key!
update atum_private.cloud_occurrences
set state = 'completed', outcome = 'answered', transaction_id = gen_random_uuid(), published_event = '$agentReply2'
where id = current_setting('c.occ2')::uuid;

select is(
  (select j->'command' from jsonb_array_elements(atum.capture_status(current_setting('c.owner1')::uuid, 0)->'jobs') j
   where j->>'jobId' = current_setting('c.job2_id'))->>'state',
  'reply_published',
  'completed occurrence with published_event projects reply_published in capture_status');
select ok(
  (select sealed_key_material is null and purged_at is not null
   from atum_private.capture_grants where job_id = current_setting('c.job2_id')::uuid),
  'completed occurrence purges sealed key material via trigger');

-- ── 8. R1b Send Offer, Grant Revocation, and Agent-Unavailable R5 Fallback ───────────

select set_config('c.job3_id',
  (atum.capture_intake(
    current_setting('c.owner1')::uuid, 'FIXTUREDEVICE',
    pg_temp.intake_payload('3b5e2c1a-5f49-4e91-b7c8-272d08125aa3', '!voiceCapture:matrix.example', '$evt3', 'FIXTUREDEVICE'),
    'kms-sealed-envelope-3', repeat('5', 64)
  )->'job'->>'jobId'), true);

select atum.capture_worker_claim(current_setting('c.ctrl')::uuid, current_setting('c.ctrl_digest'), gen_random_uuid(), repeat('6', 64), 300);
select atum.capture_worker_submit_transcript(
  current_setting('c.ctrl')::uuid, current_setting('c.ctrl_digest'),
  current_setting('c.job3_id')::uuid, repeat('6', 64),
  jsonb_build_object('text', 'Maybe ask Raymond later.', 'language', 'en', 'durationS', 4.0, 'segments', '[]'::jsonb, 'model', 'large-v3-turbo')
);
select atum.capture_route_apply(
  current_setting('c.job3_id')::uuid,
  '{"outcome":"deliver","route":"inbox","receiptCode":"R1b","offerAgentUserId":"@raymond:matrix.example"}'::jsonb
);
select set_config('c.done3',
  atum.capture_delivery_complete(
    current_setting('c.job3_id')::uuid,
    '{"action":"ack","title":"Maybe ask Raymond","path":"Brain/0. Inbox/2026-12-01 1432 Voice – Maybe ask Raymond [3b5e2c].md"}'::jsonb
  )::text, true);

select is(current_setting('c.done3')::jsonb->'job'->'receipt'->>'code', 'R1b', 'R1b done job carries offer receipt');
select ok(current_setting('c.done3')::jsonb->'job' ? 'transcriptSha256', 'R1b done job carries transcriptSha256');
select ok((select sealed_key_material is null from atum_private.capture_grants where job_id = current_setting('c.job3_id')::uuid),
  'R1b done job purged sealed key material');

-- Accept R1b offer -> transitions to command (source=offer), purged key stays purged!
select set_config('c.offer_cmd',
  atum.capture_decide(
    current_setting('c.owner1')::uuid,
    '3b5e2c1a-5f49-4e91-b7c8-272d08125aa3'::uuid,
    jsonb_build_object('action', 'send', 'agentUserId', '@raymond:matrix.example',
      'transcriptSha256', atum_private.capture_hex_hash('Maybe ask Raymond later.'))
  )::text, true);
select is(current_setting('c.offer_cmd')::jsonb->'job'->>'state', 'command', 'accepting R1b offer transitions job to command');
select ok((select sealed_key_material is null from atum_private.capture_grants where job_id = current_setting('c.job3_id')::uuid),
  'accepting R1b offer keeps purged sealed key NULL');

-- Agent unavailable fallback (R5) on job3.
select is(
  atum.capture_worker_agent_unavailable(
    current_setting('c.ctrl')::uuid, current_setting('c.ctrl_digest'),
    current_setting('c.exec1')::uuid, current_setting('c.job3_id')::uuid,
    jsonb_build_object(
      'action', 'agent_unavailable',
      'occurrenceAt', (select occurrence_at_ms from atum_private.capture_commands where job_id = current_setting('c.job3_id')::uuid),
      'agentUserId', '@raymond:matrix.example',
      'skipReason', 'missed'
    )
  ),
  '{"state":"delivering"}'::jsonb,
  'agent_unavailable transitions command job to delivering R5');

-- Revocation before key release purges key material and fails release_key.
select set_config('c.job4_id',
  (atum.capture_intake(
    current_setting('c.owner1')::uuid, 'FIXTUREDEVICE',
    pg_temp.intake_payload('4b5e2c1a-5f49-4e91-b7c8-272d08125aa4', '!voiceCapture:matrix.example', '$evt4', 'FIXTUREDEVICE'),
    'kms-sealed-envelope-4', repeat('7', 64)
  )->'job'->>'jobId'), true);
select atum.capture_worker_claim(current_setting('c.ctrl')::uuid, current_setting('c.ctrl_digest'), gen_random_uuid(), repeat('8', 64), 300);

select is(
  atum.capture_revoke_grant(current_setting('c.owner1')::uuid, '4b5e2c1a-5f49-4e91-b7c8-272d08125aa4'::uuid)->'job'->>'reason',
  'revoked',
  'capture_revoke_grant terminates in-flight job as failed:revoked');
select ok(
  (select sealed_key_material is null and revoked_at is not null and purged_at is not null
   from atum_private.capture_grants where job_id = current_setting('c.job4_id')::uuid),
  'capture_revoke_grant purges sealed key material immediately');
select is(
  pg_temp.err(format(
    $q$select atum.capture_worker_release_key(%L::uuid, %L, %L::uuid, %L)$q$,
    current_setting('c.ctrl'), current_setting('c.ctrl_digest'), current_setting('c.job4_id'), repeat('8', 64)
  )),
  'PT409:capture_grant_revoked',
  'worker key release refused with PT409 capture_grant_revoked after revocation');
select is(
  pg_temp.err(format(
    $q$select atum.capture_revoke_grant(%L::uuid, '4b5e2c1a-5f49-4e91-b7c8-272d08125aa4'::uuid)$q$,
    current_setting('c.owner2')
  )),
  'PT404:capture_not_found',
  'unowned capture revocation returns PT404 capture_not_found');

-- ── 9. Spoken Aliases, Jev Capture Digest, and Sweeper ───────────────────────────────

select is(
  atum.capture_set_aliases(current_setting('c.owner1')::uuid, '@raymond:matrix.example', '["Ray", "Anh Raymond"]'::jsonb)->'aliases',
  '["Ray", "Anh Raymond"]'::jsonb,
  'capture_set_aliases stores up to 3 spoken aliases');

select is(
  pg_temp.err(format(
    $q$select atum.capture_set_aliases(%L::uuid, '@raymond:matrix.example', '["Lưu vào Drive"]'::jsonb)$q$,
    current_setting('c.owner1')
  )),
  'PT409:capture_alias_conflict',
  'filing phrase alias rejected with PT409 capture_alias_conflict');

select is(
  pg_temp.err(format(
    $q$select atum.capture_set_aliases(%L::uuid, '@raymond:matrix.example', '["Ray", "Rày"]'::jsonb)$q$,
    current_setting('c.owner1')
  )),
  'PT409:capture_alias_conflict',
  'diacritic-equivalent duplicate alias rejected with PT409 capture_alias_conflict');

select is(
  pg_temp.err(format(
    $q$select atum.capture_set_aliases(%L::uuid, '@raymond:matrix.example', '["Linh"]'::jsonb)$q$,
    current_setting('c.owner1')
  )),
  'PT409:capture_alias_conflict',
  'alias colliding with another owned agent display name rejected with PT409 capture_alias_conflict');

select is(
  pg_temp.err(format(
    $q$select atum.capture_set_aliases(%L::uuid, '@linh:matrix.example', '["ray"]'::jsonb)$q$,
    current_setting('c.owner1')
  )),
  'PT409:capture_alias_conflict',
  'alias colliding with another owned agent alias rejected with PT409 capture_alias_conflict');

select is(
  pg_temp.err(format(
    $q$select atum.capture_set_aliases(%L::uuid, '@raymond:matrix.example', '["A", "B", "C", "D"]'::jsonb)$q$,
    current_setting('c.owner1')
  )),
  'PT400:capture_invalid_request',
  'more than 3 aliases rejected with PT400 capture_invalid_request');

select is(
  atum.capture_set_aliases(current_setting('c.owner1')::uuid, '@raymond:matrix.example', '[]'::jsonb)->'aliases',
  '[]'::jsonb,
  'clearing aliases with empty array succeeds');

-- Jev capture digest check (strictly capture namespace only).
insert into atum.matrix_group_routes (owner, room, event, candidates, request_sha256, state, response)
values (
  current_setting('c.owner1')::uuid,
  '!capture-0b5e2c1a5f494e91b7c8272d08125aa0:capture.atum.invalid',
  '$cmd-b3c317e8253f2969995eaa07019b9a0a',
  '["@raymond:matrix.example"]'::jsonb,
  repeat('d', 64),
  'completed',
  '{"answers":{"agent_0":{"type":"noul","noul":0.95}}}'::jsonb
);

select is(
  atum.capture_jev_request_digest(
    current_setting('c.owner1')::uuid,
    '!capture-0b5e2c1a5f494e91b7c8272d08125aa0:capture.atum.invalid',
    '$cmd-b3c317e8253f2969995eaa07019b9a0a'
  ),
  repeat('d', 64),
  'capture_jev_request_digest returns stored System One request_sha256');

select is(
  pg_temp.err(format(
    $q$select atum.capture_jev_request_digest(%L::uuid, '!realGroup:matrix.example', '$evt1')$q$,
    current_setting('c.owner1')
  )),
  'PT400:capture_invalid_request',
  'capture_jev_request_digest rejects non-capture room/event namespaces');

-- Sweeper: expire 24h confirmation -> delivering R1, and expire 7d sealed key -> purged.
-- Use transaction-stable now() so issued_at/expires_at stay exactly 7 days apart (P1-4).
select set_config('c.job5_id',
  (atum.capture_intake(
    current_setting('c.owner1')::uuid, 'FIXTUREDEVICE',
    pg_temp.intake_payload('5b5e2c1a-5f49-4e91-b7c8-272d08125aa5', '!voiceCapture:matrix.example', '$evt5', 'FIXTUREDEVICE'),
    'kms-sealed-envelope-5', repeat('9', 64)
  )->'job'->>'jobId'), true);
update atum_private.capture_jobs
set state = 'needs_confirmation',
    transcript = 'Wait what?',
    transcript_sha256 = atum_private.capture_hex_hash('Wait what?'),
    candidate_agent_user_ids = '["@raymond:matrix.example"]'::jsonb,
    confirmation_expires_at = now() - interval '1 minute'
where id = current_setting('c.job5_id')::uuid;
update atum_private.capture_grants
set issued_at = now() - interval '8 days',
    expires_at = now() - interval '1 day'
where job_id = current_setting('c.job5_id')::uuid;

select set_config('c.sweep', atum.capture_sweep(50)::text, true);
select is((current_setting('c.sweep')::jsonb->>'confirmationExpired')::int, 1,
  'capture_sweep transitions expired needs_confirmation job to delivering R1');
select is((current_setting('c.sweep')::jsonb->>'keysPurged')::int, 1,
  'capture_sweep purges sealed key material older than 7 days');
select ok(
  (select state = 'delivering' and delivery_receipt_code = 'R1'
   from atum_private.capture_jobs where id = current_setting('c.job5_id')::uuid),
  'swept confirmation job is queued for Inbox R1');
select ok(
  (select sealed_key_material is null and purged_at is not null
   from atum_private.capture_grants where job_id = current_setting('c.job5_id')::uuid),
  'swept expired grant has NULL sealed_key_material');

-- ── 10. P1-2 regression: skipped occurrence purges sealed media key immediately ──────

select set_config('c.job_skip_id',
  (atum.capture_intake(
    current_setting('c.owner1')::uuid, 'FIXTUREDEVICE',
    pg_temp.intake_payload('6b5e2c1a-5f49-4e91-b7c8-272d08125aa6', '!voiceCapture:matrix.example', '$evtSkip', 'FIXTUREDEVICE'),
    'kms-sealed-envelope-skip', repeat('a', 64)
  )->'job'->>'jobId'), true);
select atum.capture_worker_claim(current_setting('c.ctrl')::uuid, current_setting('c.ctrl_digest'), gen_random_uuid(), repeat('b', 64), 300);
select atum.capture_worker_submit_transcript(
  current_setting('c.ctrl')::uuid, current_setting('c.ctrl_digest'),
  current_setting('c.job_skip_id')::uuid, repeat('b', 64),
  jsonb_build_object('text', 'Raymond, check skipped occurrence purge.', 'language', 'en', 'durationS', 3.0, 'segments', '[]'::jsonb, 'model', 'large-v3-turbo')
);
select atum.capture_route_apply(
  current_setting('c.job_skip_id')::uuid,
  '{"outcome":"needs_confirmation","candidateAgentUserIds":["@raymond:matrix.example"]}'::jsonb
);
select atum.capture_decide(
  current_setting('c.owner1')::uuid,
  '6b5e2c1a-5f49-4e91-b7c8-272d08125aa6'::uuid,
  jsonb_build_object('action', 'send', 'transcriptSha256', atum_private.capture_hex_hash('Raymond, check skipped occurrence purge.'))
);
select set_config('c.disp_skip',
  atum.capture_command_dispatch(
    current_setting('c.ctrl')::uuid, current_setting('c.ctrl_digest'),
    current_setting('c.exec1')::uuid, current_setting('c.lease1')::uuid,
    '6b5e2c1a-5f49-4e91-b7c8-272d08125aa6'::uuid
  )::text, true);

select ok(
  (select sealed_key_material is not null from atum_private.capture_grants where job_id = current_setting('c.job_skip_id')::uuid),
  'P1-2 setup: grant holds sealed key material prior to skipped occurrence');

insert into atum_private.cloud_occurrences (
  owner, agent, executor, schedule_id, occurrence_at_ms, definition_digest,
  catchup_window_ms, room, state, skip_reason, expires_at
) values (
  current_setting('c.owner1')::uuid,
  current_setting('c.agent1')::uuid,
  current_setting('c.exec1')::uuid,
  current_setting('c.disp_skip')::jsonb->>'scheduleId',
  (current_setting('c.disp_skip')::jsonb->>'occurrenceAt')::bigint,
  current_setting('c.disp_skip')::jsonb->>'definitionDigest',
  600000,
  current_setting('c.disp_skip')::jsonb->>'roomId',
  'skipped',
  'unfunded',
  now() + interval '10 minutes'
);

select ok(
  (select sealed_key_material is null and purged_at is not null
   from atum_private.capture_grants where job_id = current_setting('c.job_skip_id')::uuid),
  'P1-2: skipped occurrence immediately purges sealed key material via trigger');
select ok(
  (select terminal_at is not null
   from atum_private.capture_jobs where id = current_setting('c.job_skip_id')::uuid),
  'P1-2: skipped occurrence stamps terminal_at on capture job');

-- ── 10b. Sol R2 P1 regression: pre-claim capture_cancel and capture_revoke_grant ─────

-- Pre-claim capture_cancel on a dispatching command with no cloud_occurrences row yet:
select set_config('c.job_prestop_id',
  (atum.capture_intake(
    current_setting('c.owner1')::uuid, 'FIXTUREDEVICE',
    pg_temp.intake_payload('7c6f3d2b-6a50-4f92-a8d9-383e19236bb7', '!voiceCapture:matrix.example', '$evtPreStop', 'FIXTUREDEVICE'),
    'kms-sealed-envelope-prestop', repeat('a', 64)
  )->'job'->>'jobId'), true);
select atum.capture_worker_claim(current_setting('c.ctrl')::uuid, current_setting('c.ctrl_digest'), gen_random_uuid(), repeat('b', 64), 300);
select atum.capture_worker_submit_transcript(
  current_setting('c.ctrl')::uuid, current_setting('c.ctrl_digest'),
  current_setting('c.job_prestop_id')::uuid, repeat('b', 64),
  jsonb_build_object('text', 'Raymond, stop before claim.', 'language', 'en', 'durationS', 2.0, 'segments', '[]'::jsonb, 'model', 'large-v3-turbo')
);
select atum.capture_route_apply(
  current_setting('c.job_prestop_id')::uuid,
  '{"outcome":"needs_confirmation","candidateAgentUserIds":["@raymond:matrix.example"]}'::jsonb
);
select atum.capture_decide(
  current_setting('c.owner1')::uuid,
  '7c6f3d2b-6a50-4f92-a8d9-383e19236bb7'::uuid,
  jsonb_build_object('action', 'send', 'transcriptSha256', atum_private.capture_hex_hash('Raymond, stop before claim.'))
);
select atum.capture_command_dispatch(
  current_setting('c.ctrl')::uuid, current_setting('c.ctrl_digest'),
  current_setting('c.exec1')::uuid, current_setting('c.lease1')::uuid,
  '7c6f3d2b-6a50-4f92-a8d9-383e19236bb7'::uuid
);
select set_config('c.prestop_rev_before',
  (select status_revision::text from atum_private.capture_jobs where id = current_setting('c.job_prestop_id')::uuid), true);
select is(
  atum.capture_cancel(current_setting('c.owner1')::uuid, '7c6f3d2b-6a50-4f92-a8d9-383e19236bb7'::uuid)->>'state',
  'stop_requested',
  'Sol R2 P1: pre-claim capture_cancel succeeds without calling cloud_stop_turn with null occurrence');
select ok(
  (select terminal_at is not null and status_revision > current_setting('c.prestop_rev_before')::bigint
   from atum_private.capture_jobs where id = current_setting('c.job_prestop_id')::uuid),
  'Sol R2 P1: pre-claim capture_cancel stamps terminal_at and bumps status_revision');
select ok(
  (select sealed_key_material is null and purged_at is not null
   from atum_private.capture_grants where job_id = current_setting('c.job_prestop_id')::uuid),
  'Sol R2 P1: pre-claim capture_cancel purges sealed_key_material');
select ok(
  not exists (
    select 1 from jsonb_array_elements(
      atum.capture_commands_ready(
        current_setting('c.ctrl')::uuid, current_setting('c.ctrl_digest'),
        current_setting('c.exec1')::uuid, current_setting('c.lease1')::uuid
      )->'commands'
    ) el
    where el->>'captureId' = '7c6f3d2b-6a50-4f92-a8d9-383e19236bb7'
  ),
  'Sol R2 P1: pre-claim stopped command is excluded from capture_commands_ready');

-- Pre-claim capture_revoke_grant on a dispatching command with no cloud_occurrences row yet:
select set_config('c.job_prerev_id',
  (atum.capture_intake(
    current_setting('c.owner1')::uuid, 'FIXTUREDEVICE',
    pg_temp.intake_payload('8d704e3c-7b61-4093-b9e0-494f2a347cc8', '!voiceCapture:matrix.example', '$evtPreRev', 'FIXTUREDEVICE'),
    'kms-sealed-envelope-prerev', repeat('a', 64)
  )->'job'->>'jobId'), true);
select atum.capture_worker_claim(current_setting('c.ctrl')::uuid, current_setting('c.ctrl_digest'), gen_random_uuid(), repeat('b', 64), 300);
select atum.capture_worker_submit_transcript(
  current_setting('c.ctrl')::uuid, current_setting('c.ctrl_digest'),
  current_setting('c.job_prerev_id')::uuid, repeat('b', 64),
  jsonb_build_object('text', 'Raymond, revoke before claim.', 'language', 'en', 'durationS', 2.0, 'segments', '[]'::jsonb, 'model', 'large-v3-turbo')
);
select atum.capture_route_apply(
  current_setting('c.job_prerev_id')::uuid,
  '{"outcome":"needs_confirmation","candidateAgentUserIds":["@raymond:matrix.example"]}'::jsonb
);
select atum.capture_decide(
  current_setting('c.owner1')::uuid,
  '8d704e3c-7b61-4093-b9e0-494f2a347cc8'::uuid,
  jsonb_build_object('action', 'send', 'transcriptSha256', atum_private.capture_hex_hash('Raymond, revoke before claim.'))
);
select atum.capture_command_dispatch(
  current_setting('c.ctrl')::uuid, current_setting('c.ctrl_digest'),
  current_setting('c.exec1')::uuid, current_setting('c.lease1')::uuid,
  '8d704e3c-7b61-4093-b9e0-494f2a347cc8'::uuid
);
select set_config('c.prerev_rev_before',
  (select status_revision::text from atum_private.capture_jobs where id = current_setting('c.job_prerev_id')::uuid), true);
select is(
  (atum.capture_revoke_grant(current_setting('c.owner1')::uuid, '8d704e3c-7b61-4093-b9e0-494f2a347cc8'::uuid)->>'revoked')::boolean,
  true,
  'Sol R2 P1: pre-claim capture_revoke_grant succeeds');
select ok(
  (select terminal_at is not null and status_revision > current_setting('c.prerev_rev_before')::bigint
   from atum_private.capture_jobs where id = current_setting('c.job_prerev_id')::uuid),
  'Sol R2 P1: pre-claim capture_revoke_grant stamps terminal_at and bumps status_revision');
select ok(
  (select sealed_key_material is null and purged_at is not null
   from atum_private.capture_grants where job_id = current_setting('c.job_prerev_id')::uuid),
  'Sol R2 P1: pre-claim capture_revoke_grant purges sealed_key_material');
select ok(
  not exists (
    select 1 from jsonb_array_elements(
      atum.capture_commands_ready(
        current_setting('c.ctrl')::uuid, current_setting('c.ctrl_digest'),
        current_setting('c.exec1')::uuid, current_setting('c.lease1')::uuid
      )->'commands'
    ) el
    where el->>'captureId' = '8d704e3c-7b61-4093-b9e0-494f2a347cc8'
  ),
  'Sol R2 P1: pre-claim revoked dispatching command is excluded from capture_commands_ready');

-- ── 11. P1-3 regression: account deletion erasure hook & complete owner purge ────────

select ok(
  position(
    'perform atum_private.capture_erase_principal(p);' || E'\n delete from atum_private.guest_contacts where owner=p;'
    in pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure)
  ) > 0,
  'P1-3: account_deletion_erase_principal invokes atum_private.capture_erase_principal(p)');

-- Re-seed an alias on c.owner1 so all 6 capture tables have live rows prior to erasure.
select atum.capture_set_aliases(current_setting('c.owner1')::uuid, '@raymond:matrix.example', '["Ray"]'::jsonb);

select ok(
  (select count(*) from atum_private.capture_grants where owner = current_setting('c.owner1')::uuid) > 0
  and (select count(*) from atum_private.capture_commands where owner = current_setting('c.owner1')::uuid) > 0
  and (select count(*) from atum_private.capture_jobs where owner = current_setting('c.owner1')::uuid) > 0
  and (select count(*) from atum_private.capture_agent_aliases where owner = current_setting('c.owner1')::uuid) > 0
  and (select count(*) from atum_private.capture_rooms where owner = current_setting('c.owner1')::uuid) > 0
  and (select count(*) from atum_private.capture_revision_counters where owner = current_setting('c.owner1')::uuid) > 0,
  'P1-3 setup: departing owner has live rows across all 6 capture tables');

select atum_private.capture_erase_principal(current_setting('c.owner1')::uuid);

select is((select count(*)::int from atum_private.capture_grants where owner = current_setting('c.owner1')::uuid), 0,
  'P1-3: capture_grants completely erased for departing owner');
select is((select count(*)::int from atum_private.capture_commands where owner = current_setting('c.owner1')::uuid or agent = current_setting('c.agent1')::uuid), 0,
  'P1-3: capture_commands completely erased for departing owner');
select is((select count(*)::int from atum_private.capture_jobs where owner = current_setting('c.owner1')::uuid), 0,
  'P1-3: capture_jobs (incl. transcripts & segments) completely erased for departing owner');
select is((select count(*)::int from atum_private.capture_agent_aliases where owner = current_setting('c.owner1')::uuid or agent = current_setting('c.agent1')::uuid), 0,
  'P1-3: capture_agent_aliases completely erased for departing owner');
select is((select count(*)::int from atum_private.capture_rooms where owner = current_setting('c.owner1')::uuid), 0,
  'P1-3: capture_rooms completely erased for departing owner');
select is((select count(*)::int from atum_private.capture_revision_counters where owner = current_setting('c.owner1')::uuid), 0,
  'P1-3: capture_revision_counters completely erased for departing owner');

select ok(
  (select count(*) from atum_private.capture_jobs where owner = current_setting('c.owner2')::uuid) = 1
  and (select count(*) from atum_private.capture_grants where owner = current_setting('c.owner2')::uuid) = 1
  and (select count(*) from atum_private.capture_rooms where owner = current_setting('c.owner2')::uuid) = 1
  and (select count(*) from atum_private.capture_revision_counters where owner = current_setting('c.owner2')::uuid) = 1,
  'P1-3: surviving tenant capture data remains untouched after erasure');

select * from finish();
rollback;
