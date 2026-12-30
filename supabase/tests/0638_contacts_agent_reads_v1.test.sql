\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();

-- ── 1. Security Definer, Search Path & Client-Trust ACLs ─────────────────────

select ok(
  p.prosecdef
  and p.proconfig @> array['search_path=pg_catalog, pg_temp']
  and has_function_privilege('service_role', p.oid, 'EXECUTE')
  and not has_function_privilege('anon', p.oid, 'EXECUTE')
  and not has_function_privilege('authenticated', p.oid, 'EXECUTE')
  and not has_function_privilege('ledger_service', p.oid, 'EXECUTE')
  and not has_function_privilege('atum_drive_ingress', p.oid, 'EXECUTE')
  and not has_function_privilege('atum_ratelimit_preparer', p.oid, 'EXECUTE'),
  'atum.' || p.proname || ' has pinned SECURITY DEFINER service_role-only boundary'
)
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'atum'
  and p.proname in (
    'cloud_controller_agent',
    'agent_runtime_host_contacts',
    'company_ai_channel_roster_v2',
    's2_company_channel_people'
  )
order by p.proname;

select ok(
  not has_function_privilege('service_role', p.oid, 'EXECUTE')
  and not has_function_privilege('anon', p.oid, 'EXECUTE')
  and not has_function_privilege('authenticated', p.oid, 'EXECUTE')
  and not has_function_privilege('ledger_service', p.oid, 'EXECUTE')
  and not has_function_privilege('atum_drive_ingress', p.oid, 'EXECUTE'),
  'atum_private.' || p.proname || ' has empty non-owner execute grants'
)
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'atum_private'
  and p.proname in (
    'contact_facts',
    'company_channel_people_v2',
    'cloud_controller_agent_contact_facts',
    'cloud_controller_agent_pre_0638'
  )
order by p.proname;

-- Helper for asserting exact SQLSTATE + message + detail.
create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare
  v_state text;
  v_msg text;
  v_detail text;
begin
  execute p_sql;
  return 'no error';
exception when others then
  get stacked diagnostics
    v_state = returned_sqlstate,
    v_msg = message_text,
    v_detail = pg_exception_detail;
  return v_state || ':' || v_msg || coalesce(':' || nullif(v_detail, ''), '');
end $$;

-- Runs p_setup + p_probe inside an isolated subtransaction that rolls back p_setup
-- before returning the observed error or text result to the outer pgTAP transaction.
create function pg_temp.probe_err(p_setup text, p_probe text) returns text language plpgsql as $$
declare
  v_out text;
begin
  begin
    execute p_setup;
    v_out := pg_temp.err(p_probe);
    raise exception using errcode = 'PT999', message = v_out;
  exception when sqlstate 'PT999' then
    return sqlerrm;
  end;
end $$;

create function pg_temp.probe_val(p_setup text, p_query text) returns text language plpgsql as $$
declare
  v_out text;
begin
  begin
    execute p_setup;
    execute p_query into v_out;
    raise exception using errcode = 'PT999', message = coalesce(v_out, '<NULL>');
  exception when sqlstate 'PT999' then
    return sqlerrm;
  end;
end $$;

-- ── 2. Read A (Personal controller runtime `contactFacts`) ───────────────────

\ir ../../scripts/cloud-file-test-fixture.sql

set constraints all immediate;
set constraints all deferred;
do $$ begin
  if exists(select 1 from pg_trigger where tgname = 'matrix_execution_policy_default_assistant') then
    alter table atum.assistants disable trigger matrix_execution_policy_default_assistant;
    alter table atum.matrix_agents disable trigger matrix_execution_policy_default_agent;
    alter table atum_private.device_services disable trigger matrix_execution_policy_default_device;
    alter table atum.matrix_executors disable trigger matrix_execution_policy_default_executor;
    execute 'delete from atum_private.matrix_execution_policies where owner = $1 and agent = $2'
      using current_setting('f.owner')::uuid, current_setting('f.agent')::uuid;
  end if;
end $$;

-- Record owner's human MXID and create active contact B, suspended contact S, and another owner C.
select atum.matrix_human_user_record(
  current_setting('f.owner')::uuid,
  'https://authority.test/',
  '01JDRVCMPNXQ7R8S9T0V2W3X4Y',
  '@owner0638:authority.test'
);
select set_config('t638.subj_b', atum.matrix_resolve_principal('https://authority.test/', 'SUBJ0638B')->>'principal', true);
select atum.matrix_human_user_record(current_setting('t638.subj_b')::uuid, 'https://authority.test/', 'SUBJ0638B', '@binh0638:authority.test');
select set_config('t638.subj_s', atum.matrix_resolve_principal('https://authority.test/', 'SUBJ0638S')->>'principal', true);
select atum.matrix_human_user_record(current_setting('t638.subj_s')::uuid, 'https://authority.test/', 'SUBJ0638S', '@susp0638:authority.test');
select set_config('t638.other_owner', atum.matrix_resolve_principal('https://authority.test/', 'OTHER0638')->>'principal', true);
select atum.matrix_human_user_record(current_setting('t638.other_owner')::uuid, 'https://authority.test/', 'OTHER0638', '@other0638:authority.test');

-- Owner saves B (with private note that must NEVER leak) and S (which will be suspended).
select atum.contact_save(
  current_setting('f.owner')::uuid, 0, '@binh0638:authority.test',
  'Bình', 'SENTINEL-PRIVATE-FRIEND', 'TOP-SECRET-NOTE-NEVER-LEAK', 'desktop'
);
select atum.contact_save(
  current_setting('f.owner')::uuid, 1, '@susp0638:authority.test',
  'Suspended Person', 'colleague', 'SUSPENDED-NOTE', 'ios'
);
-- Other owner saves B with a different sentinel to prove owner isolation.
select atum.contact_save(
  current_setting('t638.other_owner')::uuid, 0, '@binh0638:authority.test',
  'Other Alias', 'OTHER-OWNER-SECRET', 'OTHER-NOTE', 'desktop'
);
-- Suspend S after saving.
update atum.principals set state = 'suspended' where id = current_setting('t638.subj_s')::uuid;

-- Verify shared core `atum_private.contact_facts` directly.
select is(
  atum_private.contact_facts(current_setting('f.owner')::uuid),
  jsonb_build_object(
    'schemaVersion', 1,
    'bookRevision', 2,
    'contacts', jsonb_build_array(
      jsonb_build_object(
        'matrixUser', '@binh0638:authority.test',
        'alias', 'Bình',
        'relationship', 'SENTINEL-PRIVATE-FRIEND',
        'revision', 1
      )
    )
  ),
  'contact_facts returns active subjects only, preserves bookRevision, and never includes note'
);
select ok(
  atum_private.contact_facts(current_setting('f.owner')::uuid)::text not like '%TOP-SECRET-NOTE-NEVER-LEAK%'
  and atum_private.contact_facts(current_setting('f.owner')::uuid)::text not like '%OTHER-OWNER-SECRET%'
  and atum_private.contact_facts(current_setting('f.owner')::uuid)::text not like '%susp0638%',
  'contact_facts leaks neither note, suspended subject, nor another owner contact'
);

create function pg_temp.agent(p_input jsonb, p_digest text default repeat('c', 64)) returns jsonb language sql as $$
  select atum.cloud_controller_agent(
    '16100000-0000-4000-8000-000000000001',
    p_digest,
    current_setting('f.executor')::uuid,
    jsonb_build_object('executorId', current_setting('f.executor')) || p_input
  )
$$;

select set_config('t638.lease', (select r->>'leaseToken' from fl), true);
select set_config('t638.gen', (select generation::text from atum_private.cloud_lease_generations where agent = current_setting('f.agent')::uuid), true);
select set_config('t638.inv', current_setting('f.invocation'), true);

-- Existing operation (`home`) passes through wrapper unchanged.
select is(
  pg_temp.agent('{"operation":"home"}'::jsonb),
  '{"generation":0,"manifestKey":null,"manifestSha256":null,"committedAt":null}'::jsonb,
  'existing cloud_controller_agent home operation passes through unchanged'
);

-- Enqueue, take, and mark dispatched for the real dispatched owner Matrix turn from cloud-file-test-fixture.
select set_config('t638.enq', pg_temp.agent(jsonb_build_object(
  'operation', 'enqueue',
  'source', 'matrix',
  'roomId', '!files:test',
  'eventId', '$files',
  'requestHash', repeat('a', 64),
  'hashVersion', 2,
  'senderDevice', 'OWNER',
  'origin', jsonb_build_object('kind', 'other')
))::text, true);
select set_config('t638.seq', (current_setting('t638.enq')::jsonb->>'seq'), true);

-- Refusal while item is queued (not taken).
select is(
  pg_temp.err(format(
    'select pg_temp.agent(%L::jsonb)',
    jsonb_build_object(
      'operation', 'contactFacts',
      'seq', current_setting('t638.seq')::bigint,
      'leaseToken', current_setting('t638.lease'),
      'invocationId', current_setting('t638.inv'),
      'roomId', '!files:test',
      'eventId', '$files'
    )
  )),
  'PT409:matrix_conflict:not_taken',
  'Read A refuses contactFacts before queue item is taken'
);

select set_config('t638.take', pg_temp.agent(jsonb_build_object(
  'operation', 'take',
  'leaseToken', current_setting('t638.lease')
))::text, true);

-- Refusal while item is taken but not yet dispatched.
select is(
  pg_temp.err(format(
    'select pg_temp.agent(%L::jsonb)',
    jsonb_build_object(
      'operation', 'contactFacts',
      'seq', current_setting('t638.seq')::bigint,
      'leaseToken', current_setting('t638.lease'),
      'invocationId', current_setting('t638.inv'),
      'roomId', '!files:test',
      'eventId', '$files'
    )
  )),
  'P0001:matrix_denied:not_eligible',
  'Read A refuses contactFacts while taken item is not yet dispatched'
);

select is(
  pg_temp.agent(jsonb_build_object(
    'operation', 'dispatched',
    'seq', current_setting('t638.seq')::bigint,
    'leaseToken', current_setting('t638.lease'),
    'invocationId', current_setting('t638.inv')
  )),
  '{"ok":true}'::jsonb,
  'existing dispatched operation succeeds through wrapper'
);

create function pg_temp.cf_input(p_override jsonb default '{}'::jsonb) returns jsonb language sql as $$
  select jsonb_build_object(
    'operation', 'contactFacts',
    'seq', current_setting('t638.seq')::bigint,
    'leaseToken', current_setting('t638.lease'),
    'invocationId', current_setting('t638.inv'),
    'roomId', '!files:test',
    'eventId', '$files'
  ) || p_override
$$;

-- Read A POSITIVE test: succeeds against real dispatched owner invocation.
select is(
  pg_temp.agent(pg_temp.cf_input()),
  jsonb_build_object(
    'schemaVersion', 1,
    'bookRevision', 2,
    'contacts', jsonb_build_array(
      jsonb_build_object(
        'matrixUser', '@binh0638:authority.test',
        'alias', 'Bình',
        'relationship', 'SENTINEL-PRIVATE-FRIEND',
        'revision', 1
      )
    )
  ),
  'Read A contactFacts succeeds for a real dispatched owner invocation (no note, active subjects only)'
);

-- Read A REFUSAL: Check 1 (extra key / wrong executorId).
select is(
  pg_temp.err(format('select pg_temp.agent(%L::jsonb)', pg_temp.cf_input('{"extra":1}'::jsonb))),
  '22023:matrix_invalid:invalid',
  'Read A Check 1: extra key refused as invalid'
);
select is(
  pg_temp.err(format(
    'select atum.cloud_controller_agent(%L::uuid,%L,%L::uuid,%L::jsonb)',
    '16100000-0000-4000-8000-000000000001', repeat('c', 64), current_setting('f.executor'),
    (jsonb_build_object('executorId', gen_random_uuid()) || pg_temp.cf_input())
  )),
  '22023:matrix_invalid:invalid',
  'Read A Check 1: mismatched executorId refused as invalid'
);

-- Read A REFUSAL: Check 2 (stale controller credential).
select is(
  pg_temp.err(format('select pg_temp.agent(%L::jsonb,%L)', pg_temp.cf_input(), repeat('f', 64))),
  'P0001:matrix_denied',
  'Read A Check 2: stale controller credential refused'
);

-- Read A REFUSAL: Check 3 (enrollment not trusted).
select is(
  pg_temp.probe_err(
    $$update atum_private.cloud_enrollments set trust = 'pending' where executor = current_setting('f.executor')::uuid$$,
    format('select pg_temp.agent(%L::jsonb)', pg_temp.cf_input())
  ),
  'P0001:matrix_denied:not_eligible',
  'Read A Check 3: untrusted enrollment refused'
);

-- Read A REFUSAL: Check 4 (non-personal app agent: app_id is not null).
select is(
  pg_temp.probe_err(
    $$insert into atum.apps(id, slug, display_name, verification_tier)
      values('63800000-0000-4000-8000-000000000010', 'app0638', 'App 0638', 'unverified');
      insert into atum.app_subjects(id, app_id, subject_token, principal)
      values('63800000-0000-4000-8000-000000000011', '63800000-0000-4000-8000-000000000010', 'ps_' || repeat('A', 43), current_setting('f.owner')::uuid);
      insert into atum.app_installations(id, app_id, subject_id, principal)
      values('63800000-0000-4000-8000-000000000012', '63800000-0000-4000-8000-000000000010', '63800000-0000-4000-8000-000000000011', current_setting('f.owner')::uuid);
      update atum.matrix_agents set app_id = '63800000-0000-4000-8000-000000000010', installation_id = '63800000-0000-4000-8000-000000000012'
      where principal = current_setting('f.agent')::uuid$$,
    format('select pg_temp.agent(%L::jsonb)', pg_temp.cf_input())
  ),
  'P0001:matrix_denied:not_eligible',
  'Read A Check 4: non-personal agent (app_id is not null) refused'
);

-- Read A REFUSAL & POSITIVE: Check 5 (runtime is controller/active/running).
select is(
  pg_temp.probe_err(
    $$insert into atum_private.agent_runtime(agent, owner, runtime, generation, state, desired, computer)
      values(current_setting('f.agent')::uuid, current_setting('f.owner')::uuid, 'hermes', 1, 'active', 'running', gen_random_uuid())$$,
    format('select pg_temp.agent(%L::jsonb)', pg_temp.cf_input())
  ),
  'P0001:matrix_denied:not_eligible',
  'Read A Check 5: hermes runtime refused on controller contactFacts'
);
select is(
  pg_temp.probe_err(
    $$insert into atum_private.agent_runtime(agent, owner, runtime, generation, state, desired)
      values(current_setting('f.agent')::uuid, current_setting('f.owner')::uuid, 'controller', 1, 'active', 'draining')$$,
    format('select pg_temp.agent(%L::jsonb)', pg_temp.cf_input())
  ),
  'P0001:matrix_denied:not_eligible',
  'Read A Check 5: draining controller runtime refused'
);
select is(
  pg_temp.probe_val(
    $$insert into atum_private.agent_runtime(agent, owner, runtime, generation, state, desired)
      values(current_setting('f.agent')::uuid, current_setting('f.owner')::uuid, 'controller', 1, 'active', 'running')$$,
    format('select pg_temp.agent(%L::jsonb)->>''bookRevision''', pg_temp.cf_input())
  ),
  '2',
  'Read A Check 5: explicit controller/active/running runtime row is allowed'
);

-- Read A REFUSAL: Check 6 (stale lease token / expired lease).
select is(
  pg_temp.err(format('select pg_temp.agent(%L::jsonb)', pg_temp.cf_input(jsonb_build_object('leaseToken', gen_random_uuid())))),
  'P0001:matrix_denied:stale_term',
  'Read A Check 6: wrong leaseToken refused as stale_term'
);
select is(
  pg_temp.probe_err(
    $$update atum_private.matrix_executor_leases set expires_at = clock_timestamp() - interval '1 second'
      where agent = current_setting('f.agent')::uuid$$,
    format('select pg_temp.agent(%L::jsonb)', pg_temp.cf_input())
  ),
  'P0001:matrix_denied:stale_term',
  'Read A Check 6: expired lease refused as stale_term'
);

-- Read A REFUSAL: Check 7 (item taken by an earlier lease term — NO earlier-term exceptions).
select is(
  pg_temp.probe_err(
    $$update atum_private.cloud_agent_queue
      set taken_lease_generation = taken_lease_generation + 1
      where agent_principal = current_setting('f.agent')::uuid and seq = current_setting('t638.seq')::bigint$$,
    format('select pg_temp.agent(%L::jsonb)', pg_temp.cf_input())
  ),
  'P0001:matrix_denied:stale_term',
  'Read A Check 7: item taken by different lease generation refused as stale_term'
);
select is(
  pg_temp.probe_err(
    $$update atum_private.cloud_agent_queue
      set taken_lease_token_hash = atum_private.lease_token_hash(gen_random_uuid()::text)
      where agent_principal = current_setting('f.agent')::uuid and seq = current_setting('t638.seq')::bigint$$,
    format('select pg_temp.agent(%L::jsonb)', pg_temp.cf_input())
  ),
  'P0001:matrix_denied:stale_term',
  'Read A Check 7: item taken by earlier lease token hash refused as stale_term'
);

-- Read A REFUSAL: Check 8 & 9 — named agent task with null group_mode.
select is(
  pg_temp.probe_err(
    $$update atum_private.cloud_agent_queue set sender_device = 'agent:task-alpha'
      where agent_principal = current_setting('f.agent')::uuid and seq = current_setting('t638.seq')::bigint$$,
    format('select pg_temp.agent(%L::jsonb)', pg_temp.cf_input())
  ),
  'P0001:matrix_denied:not_eligible',
  'Read A Check 8: named agent task (queue sender_device agent:*) with null group_mode refused'
);
select is(
  pg_temp.probe_err(
    $$update atum.matrix_invocations set sender_device = 'agent:task-beta'
      where fence = current_setting('t638.inv')::uuid$$,
    format('select pg_temp.agent(%L::jsonb)', pg_temp.cf_input())
  ),
  'P0001:matrix_denied:not_eligible',
  'Read A Check 9: named agent task (invocation sender_device agent:*) with null group_mode refused'
);

-- Read A REFUSAL: Check 8 — schedule-origin matrix item.
select is(
  pg_temp.probe_err(
    $$update atum_private.cloud_agent_queue set origin_kind = 'schedule'
      where agent_principal = current_setting('f.agent')::uuid and seq = current_setting('t638.seq')::bigint$$,
    format('select pg_temp.agent(%L::jsonb)', pg_temp.cf_input())
  ),
  'P0001:matrix_denied:not_eligible',
  'Read A Check 8: schedule-origin matrix item refused'
);

-- Read A REFUSAL: Check 8 & 9 — occurrence invocation & occurrence queue item.
select is(
  pg_temp.probe_err(
    $$insert into atum_private.cloud_occurrences(
        id, owner, agent, executor, schedule_id, occurrence_at_ms, definition_digest, catchup_window_ms, room, state, lease_token, expires_at
      ) values (
        current_setting('t638.inv')::uuid, current_setting('f.owner')::uuid, current_setting('f.agent')::uuid,
        current_setting('f.executor')::uuid, 'sched-0638', 1797145200000, repeat('a', 64), 300000,
        '!files:test', 'dispatched', current_setting('t638.lease')::uuid, clock_timestamp() + interval '5 minutes'
      )$$,
    format('select pg_temp.agent(%L::jsonb)', pg_temp.cf_input())
  ),
  'P0001:matrix_denied:not_eligible',
  'Read A Check 9: occurrence invocation refused via cloud_invocation_unattended'
);
select is(
  pg_temp.probe_err(
    $$insert into atum_private.cloud_occurrences(
        id, owner, agent, executor, schedule_id, occurrence_at_ms, definition_digest, catchup_window_ms, room, state, lease_token, expires_at
      ) values (
        current_setting('t638.inv')::uuid, current_setting('f.owner')::uuid, current_setting('f.agent')::uuid,
        current_setting('f.executor')::uuid, 'sched-0638b', 1797145200000, repeat('a', 64), 300000,
        '!files:test', 'dispatched', current_setting('t638.lease')::uuid, clock_timestamp() + interval '5 minutes'
      );
      update atum_private.cloud_agent_queue
      set source = 'occurrence', occurrence_id = current_setting('t638.inv')::uuid,
          origin_kind = 'schedule', event_id = null, request_hash = null, sender_device = null
      where agent_principal = current_setting('f.agent')::uuid and seq = current_setting('t638.seq')::bigint$$,
    format('select pg_temp.agent(%L::jsonb)', pg_temp.cf_input())
  ),
  'P0001:matrix_denied:not_eligible',
  'Read A Check 8: occurrence queue item (source=occurrence) refused'
);

-- Read A REFUSAL: Check 8 — follow-up item (source = 'followup').
select is(
  pg_temp.probe_err(
    $$insert into atum_private.cloud_controller_signing_keys(key_id, controller, public_key, state)
      values(
        atum_private.key_id(decode('MCowBQYDK2VwAyEAnrQg2n17oVay5fm66qtS9evHUu664MYQ6tZNNndIgIY=', 'base64')),
        '16100000-0000-4000-8000-000000000001',
        decode('MCowBQYDK2VwAyEAnrQg2n17oVay5fm66qtS9evHUu664MYQ6tZNNndIgIY=', 'base64'),
        'active'
      ) on conflict do nothing;
      select atum.device_service_enroll(current_setting('f.owner')::uuid, jsonb_build_object(
        'deviceServiceId', '63800000-0000-4000-8000-000000000099',
        'displayName', 'MacBook 0638',
        'platform', 'macos',
        'osVersion', '26.6.2',
        'identityKey', 'MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEn7MS_Ta1NcBesRiLAERvMa8mF_C4HIXDTWMQNKoAG53QotMH0l6fM9PMoM3sLL9Fss8ZWenswDiW5Fod98NpNg',
        'approvalKey', 'MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEzQA1jzcQW-YCPTcj-Z8_Jl0nUInMgICzWUqAudHJQ70kwSRyJu8CrB760jBeO10g_h2M4NNBV3kr-Km2RkhBtQ',
        'matrix', jsonb_build_object('userId', '@owner0638:authority.test', 'deviceId', 'MAC0638', 'fingerprint', 'aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho'),
        'enrollmentEpoch', 1,
        'scopes', '["terminal"]'::jsonb,
        'controllerKeys', '["plJGzaJ5hHeUynWfTlm_C9mDvu1-KPgOm21oBLYWsxg"]'::jsonb,
        'issuedAt', 1791014400000
      ), false);
      update atum_private.cloud_agent_queue
      set source = 'followup',
          parent_invocation = current_setting('t638.inv')::uuid,
          wait_device_service = '63800000-0000-4000-8000-000000000099'::uuid
      where agent_principal = current_setting('f.agent')::uuid and seq = current_setting('t638.seq')::bigint$$,
    format('select pg_temp.agent(%L::jsonb)', pg_temp.cf_input())
  ),
  'P0001:matrix_denied:not_eligible',
  'Read A Check 8: follow-up item (source=followup) refused'
);

-- Read A REFUSAL: Check 9 — meeting, shared, peer_bot invocations.
select is(
  pg_temp.probe_err(
    $$update atum.matrix_invocations
      set group_mode = 'meeting', group_origin = '$files', group_depth = 0, group_parent = null
      where fence = current_setting('t638.inv')::uuid$$,
    format('select pg_temp.agent(%L::jsonb)', pg_temp.cf_input())
  ),
  'P0001:matrix_denied:not_eligible',
  'Read A Check 9: meeting invocation refused'
);
select is(
  pg_temp.probe_err(
    $$update atum.matrix_invocations
      set group_mode = 'shared', group_origin = '$files', group_depth = 0, group_parent = null
      where fence = current_setting('t638.inv')::uuid$$,
    format('select pg_temp.agent(%L::jsonb)', pg_temp.cf_input())
  ),
  'P0001:matrix_denied:not_eligible',
  'Read A Check 9: shared invocation refused'
);
select is(
  pg_temp.probe_err(
    $$update atum.matrix_invocations
      set group_mode = 'peer_bot', group_origin = '$files', group_depth = 0, group_parent = null
      where fence = current_setting('t638.inv')::uuid$$,
    format('select pg_temp.agent(%L::jsonb)', pg_temp.cf_input())
  ),
  'P0001:matrix_denied:not_eligible',
  'Read A Check 9: peer_bot invocation refused'
);

-- Read A REFUSAL: Check 9 — completed invocation.
select is(
  pg_temp.probe_err(
    $$update atum.matrix_invocations set state = 'completed'
      where fence = current_setting('t638.inv')::uuid$$,
    format('select pg_temp.agent(%L::jsonb)', pg_temp.cf_input())
  ),
  'P0001:matrix_denied:not_eligible',
  'Read A Check 9: completed invocation refused'
);

-- Read A REFUSAL: Check 8/9 — mismatched roomId, eventId, invocationId.
select is(
  pg_temp.err(format('select pg_temp.agent(%L::jsonb)', pg_temp.cf_input('{"roomId":"!other:authority.test"}'::jsonb))),
  'P0001:matrix_denied:not_eligible',
  'Read A Check 8: mismatched roomId refused'
);
select is(
  pg_temp.err(format('select pg_temp.agent(%L::jsonb)', pg_temp.cf_input('{"eventId":"$other-event"}'::jsonb))),
  'P0001:matrix_denied:not_eligible',
  'Read A Check 8: mismatched eventId refused'
);
select is(
  pg_temp.err(format('select pg_temp.agent(%L::jsonb)', pg_temp.cf_input(jsonb_build_object('invocationId', gen_random_uuid())))),
  'P0001:matrix_denied:not_eligible',
  'Read A Check 8: mismatched invocationId refused'
);

-- ── 3. Read B (Personal native Hermes `agent_runtime_host_contacts`) ─────────

\ir fixtures/0465_hermes_chats.seed.sql

select atum.matrix_human_user_record(current_setting('ch.owner')::uuid, 'https://chats.invalid', 'CHATOWNER', '@chatowner0638:chats.invalid');
select set_config('t638.ch_b', atum.matrix_resolve_principal('https://chats.invalid', 'CHATSUBJ0638')->>'principal', true);
select atum.matrix_human_user_record(current_setting('t638.ch_b')::uuid, 'https://chats.invalid', 'CHATSUBJ0638', '@chatbinh0638:chats.invalid');
select atum.contact_save(
  current_setting('ch.owner')::uuid, 0, '@chatbinh0638:chats.invalid',
  'Bình Native', 'SENTINEL-PRIVATE-FRIEND', 'NATIVE-SECRET-NOTE', 'desktop'
);

-- Without any placement room or lifecycle room, Read B fails closed.
select is(
  pg_temp.err(format('select atum.agent_runtime_host_contacts(%L)', current_setting('ch.credential'))),
  '42501:matrix_denied',
  'Read B refuses when neither placement room nor lifecycle room exists'
);

-- Lifecycle room fallback (0490:19) works when no active placement room_id exists.
insert into atum_private.mobile_agent_lifecycle_requests(
  owner, request, input_hash, display_name, owner_device, disclosure_version,
  agent, assistant, enrollment, room_id
)
select
  current_setting('ch.owner')::uuid,
  gen_random_uuid(),
  repeat('b', 64),
  'Native Helper',
  'OWNERDEV',
  1,
  current_setting('ch.agent')::uuid,
  a.id,
  e.id,
  '!lifecycle0638:chats.invalid'
from atum.assistants a
join atum_private.cloud_enrollments e
  on e.owner = a.owner_principal and e.agent = a.principal
where a.owner_principal = current_setting('ch.owner')::uuid
  and a.principal = current_setting('ch.agent')::uuid
limit 1;

select is(
  atum.agent_runtime_host_contacts(current_setting('ch.credential')),
  jsonb_build_object(
    'owner', current_setting('ch.owner'),
    'agent', current_setting('ch.agent'),
    'generation', 1,
    'room', '!lifecycle0638:chats.invalid',
    'ownerUser', '@chatowner0638:chats.invalid',
    'agentUser', '@agent:chats.invalid',
    'contactFacts', jsonb_build_object(
      'schemaVersion', 1,
      'bookRevision', 1,
      'contacts', jsonb_build_array(
        jsonb_build_object(
          'matrixUser', '@chatbinh0638:chats.invalid',
          'alias', 'Bình Native',
          'relationship', 'SENTINEL-PRIVATE-FRIEND',
          'revision', 1
        )
      )
    )
  ),
  'Read B falls back to lifecycle room and returns active contactFacts without note'
);

-- Active placement room_id takes precedence over lifecycle room (0479:54-59).
insert into atum_private.agent_runtime_placement_hosts(computer, capacity, enabled, image, home_root, credential_binding)
values('46500000-0000-4000-8000-000000000003', 10, true, 'hermes:test', '/agents', 'opaque');
insert into atum_private.agent_runtime_placements(agent, owner, computer, disclosure_version, state, room_id)
values(current_setting('ch.agent')::uuid, current_setting('ch.owner')::uuid, '46500000-0000-4000-8000-000000000003', 1, 'active', '!placement0638:chats.invalid');
select is(
  atum.agent_runtime_host_contacts(current_setting('ch.credential'))->>'room',
  '!placement0638:chats.invalid',
  'Read B prefers active placement room_id over lifecycle fallback'
);
select ok(
  atum.agent_runtime_host_contacts(current_setting('ch.credential'))::text not like '%NATIVE-SECRET-NOTE%',
  'Read B never returns note'
);

-- Read B refuses invalid credential and inactive assistant.
select is(
  pg_temp.err($$select atum.agent_runtime_host_contacts('bad-credential-0638')$$),
  'P0001:runtime_credential_denied',
  'Read B refuses invalid runtime bearer'
);
select is(
  pg_temp.probe_err(
    $$update atum.assistants set is_default = false, status = 'retired'
      where owner_principal = current_setting('ch.owner')::uuid and principal = current_setting('ch.agent')::uuid$$,
    format('select atum.agent_runtime_host_contacts(%L)', current_setting('ch.credential'))
  ),
  '42501:matrix_denied',
  'Read B refuses retired assistant'
);

-- ── 4. Read C (Company controller v2 roster) & Read D (Company host people) ──

\set roster_checkpoint true
\ir fixtures/0412_company_ai_controller_auth.seed.sql

-- Add human member B (manager, channel lead, title SENTINEL-RED-MANAGER) in the active channel,
-- and human member M_OUT (in company Red, NOT admitted to this private channel) as another manager test.
select set_config('t638.red_b', atum.matrix_resolve_principal(current_setting('c323.issuer'), 'REDB0638')->>'principal', true);
select atum.matrix_human_user_record(current_setting('t638.red_b')::uuid, current_setting('c323.issuer'), 'REDB0638', '@redb0638:' || current_setting('c412.domain'));
insert into atum_private.company_memberships(company, member, role, state, invited_by, accepted_at, admission_epoch)
values(current_setting('c323.company')::uuid, current_setting('t638.red_b')::uuid, 'admin', 'active', current_setting('c323.owner')::uuid, clock_timestamp(), 1);
insert into atum_private.company_channel_admission_counters(company, channel, member, generation)
values(current_setting('c323.company')::uuid, current_setting('c323.channel')::uuid, current_setting('t638.red_b')::uuid, 1);
insert into atum_private.company_channel_admissions(company, channel, member, membership_epoch, generation, state)
values(current_setting('c323.company')::uuid, current_setting('c323.channel')::uuid, current_setting('t638.red_b')::uuid, 1, 1, 'active');

select set_config('t638.red_out', atum.matrix_resolve_principal(current_setting('c323.issuer'), 'REDOUT0638')->>'principal', true);
select atum.matrix_human_user_record(current_setting('t638.red_out')::uuid, current_setting('c323.issuer'), 'REDOUT0638', '@redout0638:' || current_setting('c412.domain'));
insert into atum_private.company_memberships(company, member, role, state, invited_by, accepted_at, admission_epoch)
values(current_setting('c323.company')::uuid, current_setting('t638.red_out')::uuid, 'member', 'active', current_setting('c323.owner')::uuid, clock_timestamp(), 1);

-- Ensure member refs exist for owner, red_b, and red_out, then reconcile channel room
-- and refresh task1's fixture scopeDigest for the expanded 2-human channel before setting descriptions.
insert into atum_private.company_member_refs(company, member, member_ref)
values
  (current_setting('c323.company')::uuid, current_setting('c323.owner')::uuid, repeat('A', 43)),
  (current_setting('c323.company')::uuid, current_setting('t638.red_b')::uuid, repeat('B', 43)),
  (current_setting('c323.company')::uuid, current_setting('t638.red_out')::uuid, repeat('C', 43))
on conflict (company, member) do nothing;

update atum_private.company_channel_rooms r
set create_attempted = true,
    room = '!c323:' || current_setting('c412.domain'),
    room_digest = repeat('a', 64),
    policy_witness = repeat('b', 64),
    reconciled_authority_generation = w.generation,
    reconciled_channel_generation = ch.generation,
    reconciled_manager_epoch = (select assignment_epoch from atum_private.company_channel_manager where singleton),
    reconciled_channel_state = 'active',
    reconciled_members = atum_private.company_channel_expected_members(r.company, r.channel),
    reconciled_exclusions = atum_private.company_channel_expected_exclusions(r.company, r.channel)
from atum_private.company_workspaces w, atum_private.company_channels ch
where r.company = current_setting('c323.company')::uuid
  and r.channel = current_setting('c323.channel')::uuid
  and w.principal = r.company
  and ch.company = r.company
  and ch.id = r.channel;

update atum_private.company_ai_runs
set publication_scope_digest = atum_private.company_ai_scope_current(task)->>'scopeDigest'
where task = current_setting('c323.task1')::uuid;

select set_config('t638.ref_owner', (select member_ref from atum_private.company_member_refs where company = current_setting('c323.company')::uuid and member = current_setting('c323.owner')::uuid), true);
select set_config('t638.ref_b', (select member_ref from atum_private.company_member_refs where company = current_setting('c323.company')::uuid and member = current_setting('t638.red_b')::uuid), true);
select set_config('t638.ref_out', (select member_ref from atum_private.company_member_refs where company = current_setting('c323.company')::uuid and member = current_setting('t638.red_out')::uuid), true);

-- Set B's title = 'SENTINEL-RED-MANAGER' and make B channel lead; set owner's reportsTo = B.
select atum.company_member_description_write(
  current_setting('c323.owner')::uuid, current_setting('c323.company')::uuid,
  current_setting('t638.ref_b'), 0,
  jsonb_build_object('title', 'SENTINEL-RED-MANAGER')
);
select atum.company_member_description_write(
  current_setting('c323.owner')::uuid, current_setting('c323.company')::uuid,
  current_setting('t638.ref_owner'), 0,
  jsonb_build_object('title', 'Founder', 'reportsTo', current_setting('t638.ref_b'))
);
insert into atum_private.company_channel_leads(company, channel, member, active, revision)
values(current_setting('c323.company')::uuid, current_setting('c323.channel')::uuid, current_setting('t638.red_b')::uuid, true, 1);

-- Read C POSITIVE: company_ai_channel_roster_v2 returns schemaVersion 2 with channelLead, title, reportsTo for humans and unchanged fields for assistants.
select set_config('t638.roster_v2', atum.company_ai_channel_roster_v2(
  current_setting('c323.controller')::uuid,
  current_setting('c412.digest'),
  current_setting('c323.executor')::uuid,
  jsonb_build_object('schemaVersion', 1, 'taskId', current_setting('c323.task1')::uuid, 'leaseToken', current_setting('c323.lease_token'))
)::text, true);

select is((current_setting('t638.roster_v2')::jsonb->>'schemaVersion')::int, 2, 'Read C returns schemaVersion 2');
select is(current_setting('t638.roster_v2')::jsonb->>'companyId', current_setting('c323.company'), 'Read C derives companyId from live task');
select is(current_setting('t638.roster_v2')::jsonb->>'channelId', current_setting('c323.channel'), 'Read C derives channelId from live task');
select ok(
  exists(
    select 1 from jsonb_array_elements(current_setting('t638.roster_v2')::jsonb->'members') m
    where m->>'userId' = '@redb0638:' || current_setting('c412.domain')
      and m->>'kind' = 'human'
      and m->>'role' = 'admin'
      and (m->>'channelLead')::boolean = true
      and m->>'title' = 'SENTINEL-RED-MANAGER'
      and m->'reportsTo' = 'null'::jsonb
  ),
  'Read C returns human channelLead, title, and null reportsTo'
);
select ok(
  exists(
    select 1 from jsonb_array_elements(current_setting('t638.roster_v2')::jsonb->'members') m
    where m->>'kind' = 'human'
      and m->>'role' = 'owner'
      and (m->>'channelLead')::boolean = false
      and m->>'title' = 'Founder'
      and m->>'reportsTo' = '@redb0638:' || current_setting('c412.domain')
  ),
  'Read C resolves reportsTo to manager MXID when manager is admitted to channel'
);
select ok(
  exists(
    select 1 from jsonb_array_elements(current_setting('t638.roster_v2')::jsonb->'members') m
    where m->>'kind' = 'assistant'
      and m->>'role' = 'company_cos'
      and not (m ? 'channelLead')
      and not (m ? 'title')
      and not (m ? 'reportsTo')
  ),
  'Read C assistant members carry only v1 fields (no channelLead/title/reportsTo)'
);
select ok(
  current_setting('t638.roster_v2') not like '%redout0638%',
  'Read C excludes company member not admitted to private channel'
);

-- Manager admitted to company but NOT to this channel: reportsTo is cleared to null in SQL (no cross-channel MXID leak).
select is(
  pg_temp.probe_val(
    $$select atum.company_member_description_write(
        current_setting('c323.owner')::uuid, current_setting('c323.company')::uuid,
        current_setting('t638.ref_owner'), 1,
        jsonb_build_object('reportsTo', current_setting('t638.ref_out'))
      )$$,
    $$select (m->'reportsTo')::text
      from jsonb_array_elements(
        atum.company_ai_channel_roster_v2(
          current_setting('c323.controller')::uuid,
          current_setting('c412.digest'),
          current_setting('c323.executor')::uuid,
          jsonb_build_object('schemaVersion', 1, 'taskId', current_setting('c323.task1')::uuid, 'leaseToken', current_setting('c323.lease_token'))
        )->'members'
      ) m
      where m->>'kind' = 'human' and m->>'role' = 'owner'$$
  ),
  'null',
  'Read C clears reportsTo when manager is not admitted to this channel'
);

-- v1 company_ai_channel_roster_v1 stays untouched (schemaVersion 1, 4 keys per member).
select is(
  (atum.company_ai_channel_roster_v1(
    current_setting('c323.controller')::uuid,
    current_setting('c412.digest'),
    current_setting('c323.executor')::uuid,
    jsonb_build_object('schemaVersion', 1, 'taskId', current_setting('c323.task1')::uuid, 'leaseToken', current_setting('c323.lease_token'))
  )->>'schemaVersion')::int,
  1,
  'Read C leaves company_ai_channel_roster_v1 untouched at schemaVersion 1'
);

-- Read C refuses invalid controller credential.
select throws_ok(
  $q$select atum.company_ai_channel_roster_v2(
    current_setting('c323.controller')::uuid,
    repeat('9', 64),
    current_setting('c323.executor')::uuid,
    jsonb_build_object('schemaVersion', 1, 'taskId', current_setting('c323.task1')::uuid, 'leaseToken', current_setting('c323.lease_token'))
  )$q$,
  'P0001', 'matrix_denied',
  'Read C refuses invalid controller credential'
);

-- Read D setup: bind native Hermes host runtime for c323.agent (company audience)
-- and reconcile company_channel_rooms for c323.channel.
update atum_private.company_channel_rooms r
set create_attempted = true,
    room = '!c323:' || current_setting('c412.domain'),
    room_digest = repeat('a', 64),
    policy_witness = repeat('b', 64),
    reconciled_authority_generation = w.generation,
    reconciled_channel_generation = ch.generation,
    reconciled_manager_epoch = (select assignment_epoch from atum_private.company_channel_manager where singleton),
    reconciled_channel_state = 'active',
    reconciled_members = atum_private.company_channel_expected_members(r.company, r.channel),
    reconciled_exclusions = atum_private.company_channel_expected_exclusions(r.company, r.channel)
from atum_private.company_workspaces w, atum_private.company_channels ch
where r.company = current_setting('c323.company')::uuid
  and r.channel = current_setting('c323.channel')::uuid
  and w.principal = r.company
  and ch.company = r.company
  and ch.id = r.channel;

do $$
declare
  v_comp uuid := gen_random_uuid();
  v_inc uuid := gen_random_uuid();
begin
  perform atum.agent_runtime_host_register(v_comp, v_inc, encode(sha256(convert_to('d638-host-secret', 'UTF8')), 'hex'));
  insert into atum_private.agent_runtime(agent, owner, runtime, generation, state, desired, computer, incarnation)
  values(current_setting('c323.agent')::uuid, current_setting('c323.company')::uuid, 'hermes', 1, 'active', 'running', v_comp, v_inc);
  insert into atum_private.agent_runtime_credentials(digest, agent, generation, computer, incarnation, audience, expires_at)
  values(encode(sha256(convert_to('d638-company-runtime', 'UTF8')), 'hex'), current_setting('c323.agent')::uuid, 1, v_comp, v_inc, 'owner', clock_timestamp() + interval '10 minutes');
  update atum_private.company_ai_agents
  set state = 'ready', enabled = true
  where company = current_setting('c323.company')::uuid
    and agent = current_setting('c323.agent')::uuid;
end $$;

-- Company host runtime bearer cannot call personal Read B!
select is(
  pg_temp.err($$select atum.agent_runtime_host_contacts('d638-company-runtime')$$),
  '42501:matrix_denied',
  'Read B refuses company-audience runtime bearer'
);

-- Build exact verified source proof matching s2_company_turn (0527:131-166).
select set_config('t638.d_room', '!c323:' || current_setting('c412.domain'), true);
select set_config('t638.d_source', (
  select jsonb_build_object(
    'channelId', c.id,
    'memberPrincipal', a.member,
    'admissionGeneration', a.generation,
    'channelGeneration', c.generation,
    'threadRootEventId', '$root0638'
  )::text
  from atum_private.company_channels c
  join atum_private.company_channel_admissions a on a.company = c.company and a.channel = c.id
  where c.id = current_setting('c323.channel')::uuid
    and a.member = current_setting('c323.owner')::uuid
), true);

-- Read D POSITIVE: matches Read C's shared core output exactly!
select is(
  atum.s2_company_channel_people(
    'd638-company-runtime',
    current_setting('t638.d_room'),
    '$event0638',
    current_setting('t638.d_source')::jsonb
  ),
  current_setting('t638.roster_v2')::jsonb,
  'Read D returns exact same company_channel_people_v2 payload as Read C'
);

-- Read D REFUSALS: wrong admissionGeneration, wrong channelGeneration, wrong room, non-member, personal bearer.
select is(
  pg_temp.err(format(
    'select atum.s2_company_channel_people(%L,%L,%L,%L::jsonb)',
    'd638-company-runtime', current_setting('t638.d_room'), '$event0638',
    (current_setting('t638.d_source')::jsonb || '{"admissionGeneration":999}'::jsonb)
  )),
  '42501:matrix_denied',
  'Read D refuses stale admissionGeneration'
);
select is(
  pg_temp.err(format(
    'select atum.s2_company_channel_people(%L,%L,%L,%L::jsonb)',
    'd638-company-runtime', current_setting('t638.d_room'), '$event0638',
    (current_setting('t638.d_source')::jsonb || '{"channelGeneration":999}'::jsonb)
  )),
  '42501:matrix_denied',
  'Read D refuses stale channelGeneration'
);
select is(
  pg_temp.err(format(
    'select atum.s2_company_channel_people(%L,%L,%L,%L::jsonb)',
    'd638-company-runtime', '!wrong-room:test', '$event0638',
    current_setting('t638.d_source')::jsonb
  )),
  '42501:matrix_denied',
  'Read D refuses mismatched room'
);
select is(
  pg_temp.err(format(
    'select atum.s2_company_channel_people(%L,%L,%L,%L::jsonb)',
    'd638-company-runtime', current_setting('t638.d_room'), '$event0638',
    (current_setting('t638.d_source')::jsonb || jsonb_build_object('memberPrincipal', current_setting('t638.red_out')))
  )),
  '42501:matrix_denied',
  'Read D refuses non-admitted member source'
);
select is(
  pg_temp.err(format(
    'select atum.s2_company_channel_people(%L,%L,%L,%L::jsonb)',
    current_setting('ch.credential'), current_setting('t638.d_room'), '$event0638',
    current_setting('t638.d_source')::jsonb
  )),
  'P0001:matrix_denied',
  'Read D refuses personal runtime bearer'
);

-- Team revocation (plan §4.1 step 9): revoking manager B from Red removes B from Read C & D,
-- clears owner's reportsTo, and preserves owner's title.
update atum_private.company_memberships
set state = 'removed'
where company = current_setting('c323.company')::uuid
  and member = current_setting('t638.red_b')::uuid;

update atum_private.company_channel_rooms r
set reconciled_authority_generation = w.generation,
    reconciled_channel_generation = ch.generation,
    reconciled_members = atum_private.company_channel_expected_members(r.company, r.channel),
    reconciled_exclusions = atum_private.company_channel_expected_exclusions(r.company, r.channel)
from atum_private.company_workspaces w, atum_private.company_channels ch
where r.company = current_setting('c323.company')::uuid
  and r.channel = current_setting('c323.channel')::uuid
  and w.principal = r.company
  and ch.company = r.company
  and ch.id = r.channel;

select set_config('t638.after_revoke', atum.s2_company_channel_people(
  'd638-company-runtime',
  current_setting('t638.d_room'),
  '$event0638',
  current_setting('t638.d_source')::jsonb
)::text, true);

select ok(
  current_setting('t638.after_revoke') not like '%redb0638%'
  and current_setting('t638.after_revoke') not like '%SENTINEL-RED-MANAGER%',
  'Team revocation removes revoked manager and title from Read D immediately'
);
select ok(
  exists(
    select 1 from jsonb_array_elements(current_setting('t638.after_revoke')::jsonb->'members') m
    where m->>'kind' = 'human'
      and m->>'role' = 'owner'
      and m->>'title' = 'Founder'
      and m->'reportsTo' = 'null'::jsonb
  ),
  'Team revocation clears report reportsTo while preserving report title'
);

-- Revoking requester (owner) from channel admission denies Read D immediately.
update atum_private.company_channel_admissions
set state = 'removed'
where company = current_setting('c323.company')::uuid
  and channel = current_setting('c323.channel')::uuid
  and member = current_setting('c323.owner')::uuid;

select is(
  pg_temp.err(format(
    'select atum.s2_company_channel_people(%L,%L,%L,%L::jsonb)',
    'd638-company-runtime', current_setting('t638.d_room'), '$event0638',
    current_setting('t638.d_source')::jsonb
  )),
  '42501:matrix_denied',
  'Revoking requester channel admission denies Read D immediately'
);

select * from finish();
rollback;
