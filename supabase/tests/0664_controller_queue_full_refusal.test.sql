-- 0664: shared persistent `queue_full` refusal for cloud controller Matrix intake + F2 retention.
-- Verifies:
--   1. Exact privilege/ACL, SECURITY DEFINER, search_path, RLS/client-trust, index, and cron checks.
--   2. Fresh `queue_full` at 100-per-agent and 200-per-owner caps persists terminal `dropped/queue_full`
--      and returns the exact four-key `#1350` refusal shape.
--   3. Duplicate retries (while full and after capacity returns) return the exact four-key `#1350`
--      refusal shape and never create runnable queued work; mismatched `requestHash` stays invalid.
--   4. Non-`queue_full` drops (e.g. `stale`) keep returning the three-key ordinary duplicate shape.
--   5. Non-matrix sources (`followup`, `occurrence`) and unauthorized/fenced callers never persist rows.
--   6. F2 bounded retention deletes only expired (>30d) `dropped/queue_full` rows in bounded batches
--      without disturbing rows inside the 30-day dedup window or non-`queue_full` terminal rows.

\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql

-- Finish deferred identity constraints before adjusting unrelated legacy policy triggers.
set constraints all immediate;
set constraints all deferred;
do $$ begin
  if exists(select 1 from pg_trigger where tgname = 'matrix_execution_policy_default_assistant') then
    alter table atum.assistants disable trigger matrix_execution_policy_default_assistant;
    alter table atum.matrix_agents disable trigger matrix_execution_policy_default_agent;
    alter table atum_private.device_services disable trigger matrix_execution_policy_default_device;
    alter table atum.matrix_executors disable trigger matrix_execution_policy_default_executor;
    execute 'delete from atum_private.matrix_execution_policies where owner=$1 and agent=$2'
      using current_setting('f.owner')::uuid, current_setting('f.agent')::uuid;
  end if;
end $$;

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text; v_detail text;
begin
  execute p_sql;
  return 'no error';
exception when others then
  get stacked diagnostics v_state = returned_sqlstate, v_msg = message_text, v_detail = pg_exception_detail;
  return v_state || ':' || v_msg || coalesce(':' || nullif(v_detail, ''), '');
end $$;

create function pg_temp.agent(p_input jsonb, p_digest text default repeat('c', 64)) returns jsonb language sql as $$
  select atum.cloud_controller_agent(
    '16100000-0000-4000-8000-000000000001',
    p_digest,
    current_setting('f.executor')::uuid,
    jsonb_build_object('executorId', current_setting('f.executor')) || p_input
  )
$$;

create function pg_temp.agent_err(p_input jsonb, p_digest text default repeat('c', 64)) returns text language sql as $$
  select pg_temp.err(format('select pg_temp.agent(%L::jsonb, %L)', p_input, p_digest))
$$;

create function pg_temp.m(
  p_event text,
  p_hash text default repeat('b', 64),
  p_origin jsonb default '{"kind":"other"}',
  p_room text default '!queue0664:example.invalid'
) returns jsonb language sql as $$
  select jsonb_build_object(
    'operation', 'enqueue',
    'source', 'matrix',
    'roomId', p_room,
    'eventId', p_event,
    'requestHash', p_hash,
    'hashVersion', 2,
    'senderDevice', 'PHONE0664',
    'origin', p_origin
  )
$$;

create function pg_temp.fill(p_prefix text, p_n integer) returns bigint language sql as $$
  select count(pg_temp.agent(pg_temp.m(p_prefix || n, repeat('f', 64), '{"kind":"other"}', '!fill0664:example.invalid')))
  from generate_series(1, p_n) n
$$;

create function pg_temp.free(p_prefix text) returns bigint language sql as $$
  with u as (
    update atum_private.cloud_agent_queue
       set state = 'done', terminal_reason = 'answered'
     where agent_principal = current_setting('f.agent')::uuid
       and event_id like p_prefix || '%'
       and state = 'queued'
    returning 1
  )
  select count(*) from u
$$;

create function pg_temp.live_agent() returns bigint language sql as $$
  select count(*) from atum_private.cloud_agent_queue
   where agent_principal = current_setting('f.agent')::uuid
     and state in ('queued', 'waiting_device', 'taken')
$$;

create function pg_temp.row_state(p_event text) returns text language sql as $$
  select coalesce(
    string_agg(state || '/' || coalesce(terminal_reason, '-'), ',' order by seq),
    'none'
  )
  from atum_private.cloud_agent_queue
  where agent_principal = current_setting('f.agent')::uuid
    and event_id = p_event
$$;

-- ── 1. Catalog, ACL, SECURITY DEFINER, client-trust, index, and cron checks ─────────

select ok(
  (select p.prosecdef
      and p.provolatile = 'v'
      and l.lanname = 'plpgsql'
      and p.proconfig @> array['search_path=pg_catalog, pg_temp']
     from pg_proc p
     join pg_language l on l.oid = p.prolang
    where p.oid = 'atum_private.cloud_controller_agent_pre_0316(uuid,text,uuid,jsonb)'::regprocedure),
  'pre_0316 preserves SECURITY DEFINER, plpgsql, volatile, and pinned search_path'
);

select ok(
  (select p.prosecdef
      and l.lanname = 'plpgsql'
      and p.proconfig @> array['search_path=pg_catalog, pg_temp']
     from pg_proc p
     join pg_language l on l.oid = p.prolang
    where p.oid = 'atum_private.cloud_agent_queue_refusal_retention(integer)'::regprocedure),
  'retention function is SECURITY DEFINER plpgsql with pinned search_path'
);

select ok(
  has_function_privilege('service_role', 'atum.cloud_controller_agent(uuid,text,uuid,jsonb)', 'EXECUTE')
  and not has_function_privilege('public', 'atum.cloud_controller_agent(uuid,text,uuid,jsonb)', 'EXECUTE')
  and not has_function_privilege('anon', 'atum.cloud_controller_agent(uuid,text,uuid,jsonb)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.cloud_controller_agent(uuid,text,uuid,jsonb)', 'EXECUTE')
  and not has_function_privilege('ledger_service', 'atum.cloud_controller_agent(uuid,text,uuid,jsonb)', 'EXECUTE')
  and not has_function_privilege('atum_drive_ingress', 'atum.cloud_controller_agent(uuid,text,uuid,jsonb)', 'EXECUTE'),
  'public cloud_controller_agent keeps exact service_role-only EXECUTE ACL'
);

select ok(
  not has_function_privilege('public', f, 'EXECUTE')
  and not has_function_privilege('anon', f, 'EXECUTE')
  and not has_function_privilege('authenticated', f, 'EXECUTE')
  and not has_function_privilege('service_role', f, 'EXECUTE')
  and not has_function_privilege('ledger_service', f, 'EXECUTE')
  and not has_function_privilege('atum_drive_ingress', f, 'EXECUTE'),
  format('private %s has owner-only EXECUTE ACL', f)
)
from unnest(array[
  'atum_private.cloud_controller_agent_pre_0316(uuid,text,uuid,jsonb)',
  'atum_private.cloud_agent_queue_refusal_retention(integer)'
]) f;

select ok(
  (select relrowsecurity from pg_class where oid = 'atum_private.cloud_agent_queue'::regclass)
  and (select count(*) from pg_policies where schemaname = 'atum_private' and tablename = 'cloud_agent_queue') = 0
  and not has_table_privilege('public', 'atum_private.cloud_agent_queue', 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('anon', 'atum_private.cloud_agent_queue', 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('authenticated', 'atum_private.cloud_agent_queue', 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('service_role', 'atum_private.cloud_agent_queue', 'SELECT,INSERT,UPDATE,DELETE'),
  'client-trust invariant: cloud_agent_queue stays private with RLS enabled and zero client grants/policies'
);

select ok(
  to_regclass('atum_private.cloud_agent_queue_refusal_retention_idx') is not null,
  'partial retention index cloud_agent_queue_refusal_retention_idx is installed'
);

-- Do not parse a reference to cron.job on installations without the scheduler.
select to_regclass('cron.job') is not null and to_regprocedure('cron.schedule(text,text,text)') is not null as has_cron \gset
\if :has_cron
select ok(
  exists (
    select 1 from cron.job
     where jobname = 'atum-cloud-queue-refusal-retention'
       and schedule = '55 * * * *'
       and command = 'select atum_private.cloud_agent_queue_refusal_retention()'
  ),
  'pg_cron retention job is registered when cron.job is present'
);
\else
select skip('pg_cron is absent', 1);
\endif

-- ── 2. Agent cap (100): fresh refusal, duplicate while full, duplicate after capacity returns ──

select is(pg_temp.fill('$fillA_', 100), 100::bigint, 'fill 100 live items on agent');

create temporary table res_fresh as
  select pg_temp.agent(pg_temp.m('$qf_agent')) as r;

select is(
  (select r - 'seq' from res_fresh),
  '{"state":"dropped","duplicate":false,"terminalReason":"queue_full"}'::jsonb,
  '101st matrix event returns exact #1350 fresh refusal shape'
);
select ok(
  (select jsonb_typeof(r->'seq') = 'number' and (r->>'seq')::bigint >= 1 from res_fresh),
  'fresh refusal returns positive integer seq'
);
select is(pg_temp.row_state('$qf_agent'), 'dropped/queue_full', 'fresh refusal persists one dropped/queue_full row');
select is(pg_temp.live_agent(), 100::bigint, 'refusal row does not count toward live agent cap');

select is(
  pg_temp.agent(pg_temp.m('$qf_agent')),
  jsonb_build_object(
    'seq', (select (r->>'seq')::bigint from res_fresh),
    'state', 'dropped',
    'duplicate', true,
    'terminalReason', 'queue_full'
  ),
  'duplicate retry while still full returns exact #1350 duplicate refusal shape with same seq'
);

-- Registered device origin at cap is accepted and persisted; unregistered device origin is rejected without a row.
insert into atum_private.cloud_controller_signing_keys(key_id, controller, public_key, state)
values (
  atum_private.key_id(decode('MCowBQYDK2VwAyEAnrQg2n17oVay5fm66qtS9evHUu664MYQ6tZNNndIgIY=', 'base64')),
  '16100000-0000-4000-8000-000000000001',
  decode('MCowBQYDK2VwAyEAnrQg2n17oVay5fm66qtS9evHUu664MYQ6tZNNndIgIY=', 'base64'),
  'active'
)
on conflict (key_id) do nothing;

select atum.device_service_enroll(
  current_setting('f.owner')::uuid,
  jsonb_build_object(
    'deviceServiceId', '06640000-0000-4000-8000-000000000001',
    'displayName', 'Refusal Test Mac',
    'platform', 'macos',
    'osVersion', '26.6.2',
    'identityKey', 'MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEn7MS_Ta1NcBesRiLAERvMa8mF_C4HIXDTWMQNKoAG53QotMH0l6fM9PMoM3sLL9Fss8ZWenswDiW5Fod98NpNg',
    'approvalKey', 'MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEzQA1jzcQW-YCPTcj-Z8_Jl0nUInMgICzWUqAudHJQ70kwSRyJu8CrB760jBeO10g_h2M4NNBV3kr-Km2RkhBtQ',
    'matrix', jsonb_build_object(
      'userId', '@owner:authority.test',
      'deviceId', 'DEV0664',
      'fingerprint', 'aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho'
    ),
    'enrollmentEpoch', 1,
    'scopes', '["terminal","files","computer","send_file"]'::jsonb,
    'controllerKeys', '["plJGzaJ5hHeUynWfTlm_C9mDvu1-KPgOm21oBLYWsxg"]'::jsonb,
    'issuedAt', 1791014400000
  ),
  false
);

select is(
  pg_temp.agent(pg_temp.m(
    '$qf_dev_ok',
    repeat('b', 64),
    jsonb_build_object(
      'kind', 'device',
      'deviceServiceId', '06640000-0000-4000-8000-000000000001',
      'assertionHash', repeat('A', 43)
    )
  )) - 'seq',
  '{"state":"dropped","duplicate":false,"terminalReason":"queue_full"}'::jsonb,
  'registered device origin at cap records terminal refusal and returns exact #1350 shape'
);
select is(
  pg_temp.agent_err(pg_temp.m(
    '$qf_dev_bad',
    repeat('b', 64),
    jsonb_build_object(
      'kind', 'device',
      'deviceServiceId', gen_random_uuid(),
      'assertionHash', repeat('A', 43)
    )
  )),
  'PT409:matrix_conflict:queue_full',
  'at cap the original queue_full error takes precedence over device registration'
);
select is(pg_temp.row_state('$qf_dev_bad'), 'none', 'unregistered device origin persists no row');

-- Non-matrix sources still raise PT409 queue_full and write no row.
select is(
  pg_temp.agent_err(jsonb_build_object(
    'operation', 'enqueue',
    'source', 'followup',
    'roomId', '!queue0664:example.invalid',
    'eventId', '$qf_followup',
    'requestHash', repeat('b', 64),
    'hashVersion', 2,
    'parentInvocationId', gen_random_uuid(),
    'waitDeviceServiceId', gen_random_uuid(),
    'origin', jsonb_build_object('kind', 'other')
  )),
  'PT409:matrix_conflict:queue_full',
  'followup enqueue at cap still raises PT409 queue_full'
);
select is(
  pg_temp.agent_err(pg_temp.m('$followup_unknown', repeat('b', 64), jsonb_build_object(
    'kind', 'device', 'deviceServiceId', gen_random_uuid(), 'assertionHash', repeat('A', 43)
  )) || jsonb_build_object('source', 'followup', 'parentInvocationId', current_setting('f.invocation'),
    'waitDeviceServiceId', gen_random_uuid())),
  'PT409:matrix_conflict:queue_full',
  'followup at cap still raises queue_full before checking the origin device'
);
select is(
  pg_temp.agent_err(jsonb_build_object(
    'operation', 'enqueue',
    'source', 'occurrence',
    'occurrenceId', gen_random_uuid(),
    'origin', jsonb_build_object('kind', 'schedule')
  )),
  'PT409:matrix_conflict:queue_full',
  'occurrence enqueue at cap still raises PT409 queue_full'
);
select is(
  (select count(*) from atum_private.cloud_agent_queue
    where agent_principal = current_setting('f.agent')::uuid and source <> 'matrix'),
  0::bigint,
  'non-matrix refusals persist no row'
);

-- Capacity returns to 0.
select is(pg_temp.free('$fillA_'), 100::bigint, 'free all 100 live items');
select is(pg_temp.live_agent(), 0::bigint, 'agent live count returns to 0');
select is(
  pg_temp.agent_err(pg_temp.m('$qf_dev_bad', repeat('b', 64), jsonb_build_object(
    'kind', 'device', 'deviceServiceId', gen_random_uuid(), 'assertionHash', repeat('A', 43)
  ))),
  'P0001:matrix_invalid:invalid',
  'below cap an unregistered device origin remains invalid'
);

select is(
  pg_temp.agent(pg_temp.m('$qf_agent')),
  jsonb_build_object(
    'seq', (select (r->>'seq')::bigint from res_fresh),
    'state', 'dropped',
    'duplicate', true,
    'terminalReason', 'queue_full'
  ),
  'duplicate retry after capacity returns still returns exact #1350 refusal shape'
);
select is(pg_temp.row_state('$qf_agent'), 'dropped/queue_full', 'refused event stays dropped/queue_full after capacity returns');
select is(pg_temp.live_agent(), 0::bigint, 'duplicate retry after capacity returns creates zero runnable queued work');
select is(
  pg_temp.agent_err(pg_temp.m('$qf_agent', repeat('d', 64))),
  'P0001:matrix_invalid:invalid',
  'mismatched requestHash against recorded queue_full refusal still raises matrix_invalid'
);

-- Unrelated fresh event is admitted normally and taken without touching the refusal row.
create temporary table res_ok as
  select pg_temp.agent(pg_temp.m('$admitted_after')) as r;
select is(
  (select r - 'seq' from res_ok),
  '{"state":"queued","duplicate":false}'::jsonb,
  'unrelated fresh matrix event after capacity returns is admitted normally (no terminalReason)'
);
select is(
  pg_temp.agent(pg_temp.m('$admitted_after')),
  jsonb_build_object('seq', (select (r->>'seq')::bigint from res_ok), 'state', 'queued', 'duplicate', true),
  'duplicate of queued event returns ordinary 3-key shape'
);

create temporary table res_take as
  select pg_temp.agent(jsonb_build_object('operation', 'take', 'leaseToken', (select r->>'leaseToken' from fl))) as r;
select is(
  (select r#>>'{item,seq}' from res_take),
  (select r->>'seq' from res_ok),
  'take hands out the live queued item, never a dropped/queue_full row'
);

-- ── 3. Non-queue_full drop (stale) keeps ordinary 3-key duplicate response ───────────

select is(
  pg_temp.agent(jsonb_build_object(
    'operation', 'abandon',
    'seq', (select (r->>'seq')::bigint from res_ok),
    'leaseToken', (select r->>'leaseToken' from fl),
    'leaseGeneration', (select (r#>>'{item,takenLeaseGeneration}')::bigint from res_take),
    'reason', 'stale',
    'outbox', jsonb_build_object(
      'outboxId', '06640000-0000-4000-8000-0000000000f1',
      'kind', 'status',
      'statusCode', 'stopped',
      'bodySha256', repeat('a', 64),
      'bodyKey', 'v1/' || current_setting('f.owner') || '/' || current_setting('f.agent') || '/outbox/06640000-0000-4000-8000-0000000000f1'
    )
  ))->>'state',
  'dropped',
  'abandon(stale) drops the pre-dispatch item'
);
select is(pg_temp.row_state('$admitted_after'), 'dropped/stale', 'abandoned item is dropped/stale');
select is(
  pg_temp.agent(pg_temp.m('$admitted_after')),
  jsonb_build_object('seq', (select (r->>'seq')::bigint from res_ok), 'state', 'dropped', 'duplicate', true),
  'duplicate of non-queue_full (stale) drop returns ordinary 3-key shape without terminalReason'
);
select ok(
  not (pg_temp.agent(pg_temp.m('$admitted_after')) ? 'terminalReason'),
  'stale drop duplicate carries no terminalReason key'
);

-- ── 4. Owner cap (200) across sibling agents ───────────────────────────────────────

savepoint owner_cap;
create function pg_temp.sibling(n integer) returns uuid language plpgsql as $$
declare req uuid := gen_random_uuid(); b jsonb; r jsonb;
begin
  if to_regprocedure('atum.matrix_agent_create_begin(uuid,uuid,text,boolean)') is null then
    b := atum.matrix_agent_create_begin(current_setting('f.owner')::uuid, req, 'OwnerCap ' || n);
  else
    execute 'select atum.matrix_agent_create_begin($1,$2,$3,true)' into b
      using current_setting('f.owner')::uuid, req, 'OwnerCap ' || n;
  end if;
  r := atum.matrix_agent_create_finish(
    current_setting('f.owner')::uuid,
    req,
    'https://authority.test/',
    '0664-sibling-' || n,
    '@' || (b->>'username') || ':authority.test'
  );
  return (r->'agent'->>'principal')::uuid;
end $$;

select ledger.topup(current_setting('f.owner')::uuid, 120000000000, '0664 sibling hires', '0664:sibling-hires');
create temporary table cap_sibs as select pg_temp.sibling(n) as agent from generate_series(1, 2) n;
insert into atum_private.cloud_agent_queue(
  owner_principal, agent_principal, source, room_id, event_id, request_hash, origin_kind, sender_device, state
)
select current_setting('f.owner')::uuid, agent, 'matrix', '!sib0664:example.invalid', '$sib_' || n,
       repeat('5', 64), 'other', 'PHONE0664', 'queued'
  from cap_sibs cross join generate_series(1, 100) n;

select is(pg_temp.live_agent(), 0::bigint, 'tested agent has 0 live items (full headroom)');
select is(
  (select count(*) from atum_private.cloud_agent_queue
    where owner_principal = current_setting('f.owner')::uuid and state in ('queued', 'waiting_device', 'taken')),
  200::bigint,
  'owner has 200 live items across sibling agents'
);

create temporary table res_owner_cap as
  select pg_temp.agent(pg_temp.m('$qf_owner201')) as r;
select is(
  (select r - 'seq' from res_owner_cap),
  '{"state":"dropped","duplicate":false,"terminalReason":"queue_full"}'::jsonb,
  'owner cap (200) refusal returns exact #1350 fresh refusal shape'
);
select is(pg_temp.row_state('$qf_owner201'), 'dropped/queue_full', 'owner cap refusal persists dropped/queue_full row');
select is(
  pg_temp.agent(pg_temp.m('$qf_owner201')),
  jsonb_build_object(
    'seq', (select (r->>'seq')::bigint from res_owner_cap),
    'state', 'dropped',
    'duplicate', true,
    'terminalReason', 'queue_full'
  ),
  'owner cap duplicate while full returns exact #1350 duplicate refusal shape'
);

delete from atum_private.cloud_agent_queue where agent_principal in (select agent from cap_sibs);
select is(
  pg_temp.agent(pg_temp.m('$qf_owner201')),
  jsonb_build_object(
    'seq', (select (r->>'seq')::bigint from res_owner_cap),
    'state', 'dropped',
    'duplicate', true,
    'terminalReason', 'queue_full'
  ),
  'owner cap duplicate after capacity returns still returns exact #1350 refusal shape'
);
select is(pg_temp.live_agent(), 0::bigint, 'owner cap duplicate after capacity returns creates zero runnable work');
rollback to savepoint owner_cap;

-- ── 5. Stale authority and 0494 Hermes runtime fence at cap write no row ───────────

select is(pg_temp.fill('$fillAuth_', 100), 100::bigint, 'refill agent to 100 for authority checks');
select is(pg_temp.agent_err(pg_temp.m('$auth_bad_cred'), repeat('e', 64)), 'P0001:matrix_denied', 'bad credential at cap is denied');
savepoint auth_local;
update atum.matrix_agents set answering_mode = 'local' where principal = current_setting('f.agent')::uuid;
select is(pg_temp.agent_err(pg_temp.m('$auth_local')), 'P0001:matrix_denied:not_eligible', 'local answering_mode at cap is denied');
rollback to savepoint auth_local;
savepoint auth_hermes;
alter table atum_private.agent_runtime disable trigger user;
alter table atum_private.agent_runtime drop constraint agent_runtime_check1;
insert into atum_private.agent_runtime(agent, owner, runtime, state, desired)
values (current_setting('f.agent')::uuid, current_setting('f.owner')::uuid, 'hermes', 'active', 'running')
on conflict (agent) do update set runtime = 'hermes', state = 'active', desired = 'running';
select is(
  pg_temp.agent_err(pg_temp.m('$auth_hermes')),
  '55000:runtime_fenced:0494 legacy execution fence',
  'Hermes runtime agent at cap is fenced by 0494 wrapper before enqueue'
);
rollback to savepoint auth_hermes;
select is(
  (select count(*) from atum_private.cloud_agent_queue
    where agent_principal = current_setting('f.agent')::uuid and event_id like '$auth_%'),
  0::bigint,
  'unauthorized or fenced callers at cap record zero refusal rows'
);

-- ── 6. F2 bounded retention behavior ───────────────────────────────────────────────

select is(pg_temp.err('select atum_private.cloud_agent_queue_refusal_retention(0)'), '22023:invalid_request', 'retention rejects p_batch=0');
select is(pg_temp.err('select atum_private.cloud_agent_queue_refusal_retention(20001)'), '22023:invalid_request', 'retention rejects p_batch>20000');
select is(pg_temp.err('select atum_private.cloud_agent_queue_refusal_retention(null)'), '22023:invalid_request', 'retention rejects p_batch=null');

-- Backdate: $qf_agent to 31d (expired), $qf_dev_ok to 29d (inside dedup window),
-- $admitted_after (dropped/stale) to 45d, and one done row ($fillA_1) to 45d.
update atum_private.cloud_agent_queue
   set enqueued_at = clock_timestamp() - interval '31 days'
 where agent_principal = current_setting('f.agent')::uuid and event_id = '$qf_agent';
update atum_private.cloud_agent_queue
   set enqueued_at = clock_timestamp() - interval '29 days'
 where agent_principal = current_setting('f.agent')::uuid and event_id = '$qf_dev_ok';
update atum_private.cloud_agent_queue
   set enqueued_at = clock_timestamp() - interval '45 days'
 where agent_principal = current_setting('f.agent')::uuid and event_id in ('$admitted_after', '$fillA_1');

select is(
  atum_private.cloud_agent_queue_refusal_retention(10),
  1,
  'retention deletes only the expired (>30d) dropped/queue_full refusal row'
);
select is(pg_temp.row_state('$qf_agent'), 'none', 'expired >30d queue_full refusal row was pruned');
select is(pg_temp.row_state('$qf_dev_ok'), 'dropped/queue_full', '29d queue_full refusal row inside 30d dedup window survives');
select is(pg_temp.row_state('$admitted_after'), 'dropped/stale', '45d non-queue_full stale drop is untouched by retention');
select is(pg_temp.row_state('$fillA_1'), 'done/answered', '45d done row is untouched by retention');

-- Verify 29d surviving refusal still returns exact #1350 duplicate refusal shape after freeing live items.
select is(pg_temp.free('$fillAuth_'), 100::bigint, 'free filler before dedup-window recheck');
select is(
  pg_temp.agent(pg_temp.m(
    '$qf_dev_ok',
    repeat('b', 64),
    jsonb_build_object(
      'kind', 'device',
      'deviceServiceId', '06640000-0000-4000-8000-000000000001',
      'assertionHash', repeat('A', 43)
    )
  )) - 'seq',
  '{"state":"dropped","duplicate":true,"terminalReason":"queue_full"}'::jsonb,
  'surviving refusal inside 30d window keeps returning exact #1350 duplicate refusal shape'
);

-- Verify bounded batch size (p_batch=2 deletes oldest 2 of 3 expired refusal rows, second call deletes last 1).
insert into atum_private.cloud_agent_queue(
  owner_principal, agent_principal, source, room_id, event_id, request_hash,
  origin_kind, sender_device, state, terminal_reason, enqueued_at
)
select
  current_setting('f.owner')::uuid,
  current_setting('f.agent')::uuid,
  'matrix',
  '!batch0664:example.invalid',
  '$expired_batch_' || n,
  repeat('e', 64),
  'other',
  'PHONE0664',
  'dropped',
  'queue_full',
  clock_timestamp() - (interval '35 days' + make_interval(hours => n))
from generate_series(1, 3) n;

select is(atum_private.cloud_agent_queue_refusal_retention(2), 2, 'bounded batch p_batch=2 deletes at most 2 expired refusal rows');
select is(atum_private.cloud_agent_queue_refusal_retention(2), 1, 'second batch deletes the remaining 1 expired refusal row');
select is(atum_private.cloud_agent_queue_refusal_retention(2), 0, 'subsequent retention call returns 0 when no expired refusals remain');

select * from finish();
rollback;
