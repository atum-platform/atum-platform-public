\set ON_ERROR_STOP on
-- 0670: Phase A PR-5 Hot Runtime Path SQL Lean-Down.
-- Verifies:
--   1. Exact function metadata, language (host_payment_authority sql -> plpgsql),
--      SECURITY DEFINER, search_path, volatility, ownership, ACLs, md5(prosrc),
--      and untouched frozen/sibling bodies.
--   2. Partial index atum_private.agent_runtime_moving_deadline_idx shape.
--   3. Non-draining runtime credential TTL 60s -> 300s (agent_runtime_start and
--      agent_runtime_credential_renew), draining strictly capped at moving_deadline,
--      and immediate revocation via live agent_runtime state/generation/incarnation.
--   4. host_payment_authority PL/pgSQL wrapper parity + READ COMMITTED refusal
--      (SQLSTATE 25001 / payment_authority_isolation_required) + REPEATABLE READ
--      decision parity and host/binding/generation error parity.
--   5. Single-row host_bridge_binding, host_owner_notice, and the
--      agent_runtime_host_account chain parity vs predecessor snapshot-scanning
--      reference across personal, placement, company, revoked, suspended,
--      unknown-agent, wrong-host, wrong-generation, receipt, and expired-move states.
--   6. Set-based agent_runtime_host_enrollments() and idle-safe
--      ratelimit_pre_host_snapshot() byte-identical parity vs predecessor reference
--      across full state matrix (S0..S8).

-- Check READ COMMITTED refusal on host_payment_authority before entering REPEATABLE READ.
do $$
declare v_state text; v_msg text;
begin
  begin
    perform atum.host_payment_authority(
      gen_random_uuid(), gen_random_uuid(), repeat('a', 64),
      gen_random_uuid(), gen_random_uuid(), 1
    );
    perform set_config('t0670.rc_pa', 'no error', false);
  exception when others then
    get stacked diagnostics v_state = returned_sqlstate, v_msg = message_text;
    perform set_config('t0670.rc_pa', v_state || '/' || v_msg, false);
  end;
end $$;

begin isolation level repeatable read;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();

-- Helper: capture SQLSTATE/message for exact error-code parity checks.
create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text;
begin
  execute p_sql;
  return 'OK';
exception when others then
  get stacked diagnostics v_state = returned_sqlstate, v_msg = message_text;
  return v_state || '/' || v_msg;
end $$;

-- ── 1. Catalog shape, language, volatility, security, search_path, ownership, hashes, ACLs ──
select is(
  (select string_agg(
      format('%s|%s|%s|%s|%s|%s|%s',
        p.oid::regprocedure,
        l.lanname,
        p.prosecdef,
        p.provolatile,
        array_to_string(p.proconfig, ';'),
        pg_get_function_arguments(p.oid),
        pg_get_function_result(p.oid)
      ),
      E'\n' order by p.oid::regprocedure::text collate "C"
    )
   from pg_proc p
   join pg_language l on l.oid = p.prolang
   where p.oid in (
     'atum.agent_runtime_credential_renew(text)'::regprocedure,
     'atum.agent_runtime_host_enrollments()'::regprocedure,
     'atum.agent_runtime_start(uuid,uuid,text,uuid,text,bigint)'::regprocedure,
     'atum.company_pre_0543_host_account(uuid,uuid,text,uuid,uuid,bigint)'::regprocedure,
     'atum.guest_pre_0601_host_account(uuid,uuid,text,uuid,uuid,bigint)'::regprocedure,
     'atum.host_payment_authority(uuid,uuid,text,uuid,uuid,bigint)'::regprocedure,
     'atum.s2_personal_host_account(uuid,uuid,text,uuid,uuid,bigint)'::regprocedure,
     'atum_private.host_bridge_binding(uuid,uuid,text,uuid,uuid)'::regprocedure,
     'atum_private.ratelimit_pre_host_snapshot(uuid,uuid,text)'::regprocedure
   )),
  concat_ws(E'\n',
    'atum.agent_runtime_credential_renew(text)|plpgsql|t|v|search_path=pg_catalog, pg_temp|p_credential text|jsonb',
    'atum.agent_runtime_host_enrollments()|plpgsql|t|v|search_path=pg_catalog, pg_temp||jsonb',
    'atum.agent_runtime_start(uuid,uuid,text,uuid,text,bigint)|plpgsql|t|v|search_path=pg_catalog, pg_temp|p_computer uuid, p_incarnation uuid, p_digest text, p_agent uuid, p_audience text, p_generation bigint|jsonb',
    'atum.company_pre_0543_host_account(uuid,uuid,text,uuid,uuid,bigint)|plpgsql|t|v|search_path=pg_catalog, pg_temp|p_computer uuid, p_incarnation uuid, p_digest text, p_owner uuid, p_agent uuid, p_generation bigint|jsonb',
    'atum.guest_pre_0601_host_account(uuid,uuid,text,uuid,uuid,bigint)|plpgsql|t|v|search_path=pg_catalog, pg_temp|p_computer uuid, p_incarnation uuid, p_digest text, p_owner uuid, p_agent uuid, p_generation bigint|jsonb',
    'atum.host_payment_authority(uuid,uuid,text,uuid,uuid,bigint)|plpgsql|t|v|search_path=pg_catalog, pg_temp|p_computer uuid, p_incarnation uuid, p_digest text, p_owner uuid, p_agent uuid, p_generation bigint|jsonb',
    'atum.s2_personal_host_account(uuid,uuid,text,uuid,uuid,bigint)|plpgsql|t|v|search_path=pg_catalog, pg_temp|p_computer uuid, p_incarnation uuid, p_digest text, p_owner uuid, p_agent uuid, p_generation bigint|jsonb',
    'atum_private.host_bridge_binding(uuid,uuid,text,uuid,uuid)|plpgsql|t|v|search_path=pg_catalog, pg_temp|p_computer uuid, p_incarnation uuid, p_digest text, p_owner uuid, p_agent uuid|jsonb',
    'atum_private.ratelimit_pre_host_snapshot(uuid,uuid,text)|plpgsql|t|v|search_path=pg_catalog, pg_temp|p_computer uuid, p_incarnation uuid, p_digest text|jsonb'
  ),
  'all 9 modified functions keep exact signatures, return types, PL/pgSQL, SECURITY DEFINER, volatility, and pinned search_path'
);

select is(
  (select string_agg(md5(prosrc), ',' order by oid::regprocedure::text collate "C")
   from pg_proc
   where oid in (
     'atum.agent_runtime_credential_renew(text)'::regprocedure,
     'atum.agent_runtime_host_enrollments()'::regprocedure,
     'atum.agent_runtime_start(uuid,uuid,text,uuid,text,bigint)'::regprocedure,
     'atum.company_pre_0543_host_account(uuid,uuid,text,uuid,uuid,bigint)'::regprocedure,
     'atum.guest_pre_0601_host_account(uuid,uuid,text,uuid,uuid,bigint)'::regprocedure,
     'atum.host_payment_authority(uuid,uuid,text,uuid,uuid,bigint)'::regprocedure,
     'atum.s2_personal_host_account(uuid,uuid,text,uuid,uuid,bigint)'::regprocedure,
     'atum_private.host_bridge_binding(uuid,uuid,text,uuid,uuid)'::regprocedure,
     'atum_private.ratelimit_pre_host_snapshot(uuid,uuid,text)'::regprocedure
   )),
  '7b44c9931111218eac57a5a0935d9777,4a1c04033532764f23062888672f6114,77f81791c3bc53cc2540f7e652f1ec5f,261dbca1a052a831373a27a539ca1f62,0231074efb5330daf5f8c16317171fbc,34673c17712d570e5bef4df5ebff456e,ab6565d80ca6b3cce7eb7a9a24c8041a,557ef4f90c6d8ded2e586da7acf68ad2,a1cfc169f0c60113767e693879beb359',
  'all 9 modified functions match expected 0670 md5(prosrc) hashes'
);

select ok(
  (select bool_and(p.proowner = ref.proowner)
   from pg_proc p
   cross join (
     select proowner from pg_proc
     where oid = 'atum.agent_runtime_credential_check(text)'::regprocedure
   ) ref
   where p.oid in (
     'atum.agent_runtime_credential_renew(text)'::regprocedure,
     'atum.agent_runtime_host_enrollments()'::regprocedure,
     'atum.agent_runtime_start(uuid,uuid,text,uuid,text,bigint)'::regprocedure,
     'atum.company_pre_0543_host_account(uuid,uuid,text,uuid,uuid,bigint)'::regprocedure,
     'atum.guest_pre_0601_host_account(uuid,uuid,text,uuid,uuid,bigint)'::regprocedure,
     'atum.host_payment_authority(uuid,uuid,text,uuid,uuid,bigint)'::regprocedure,
     'atum.s2_personal_host_account(uuid,uuid,text,uuid,uuid,bigint)'::regprocedure,
     'atum_private.host_bridge_binding(uuid,uuid,text,uuid,uuid)'::regprocedure,
     'atum_private.ratelimit_pre_host_snapshot(uuid,uuid,text)'::regprocedure
   )),
  'all 9 modified functions preserve ownership'
);

select ok(
  has_function_privilege('service_role', f, 'execute')
  and not has_function_privilege('public', f, 'execute')
  and not has_function_privilege('anon', f, 'execute')
  and not has_function_privilege('authenticated', f, 'execute'),
  format('public RPC %s keeps service_role-only execute', f)
)
from unnest(array[
  'atum.agent_runtime_start(uuid,uuid,text,uuid,text,bigint)',
  'atum.agent_runtime_credential_renew(text)',
  'atum.host_payment_authority(uuid,uuid,text,uuid,uuid,bigint)',
  'atum.agent_runtime_host_account(uuid,uuid,text,uuid,uuid,bigint)',
  'atum.agent_runtime_host_enrollments()'
]) f;

select ok(
  not has_function_privilege(r, f, 'execute'),
  format('%s cannot execute internal helper %s', r, f)
)
from unnest(array['public', 'anon', 'authenticated', 'service_role']) r,
unnest(array[
  'atum_private.host_bridge_binding(uuid,uuid,text,uuid,uuid)',
  'atum_private.ratelimit_pre_host_snapshot(uuid,uuid,text)',
  'atum.s2_personal_host_account(uuid,uuid,text,uuid,uuid,bigint)',
  'atum.company_pre_0543_host_account(uuid,uuid,text,uuid,uuid,bigint)',
  'atum.guest_pre_0601_host_account(uuid,uuid,text,uuid,uuid,bigint)'
]) f;

-- Untouched frozen/sibling bodies verified intact.
select is(
  (select md5(prosrc) from pg_proc where oid = 'atum_private.cloud_controller_agent_pre_0316(uuid,text,uuid,jsonb)'::regprocedure),
  'ac9f4c4096cbd35a3fe719d6e1ec165b',
  'frozen cloud_controller_agent_pre_0316 untouched'
);
select is(
  (select md5(prosrc) from pg_proc where oid = 'atum.agent_runtime_credential_check(text)'::regprocedure),
  '46c7ae70ebd38a6615b34fd59a59f922',
  'agent_runtime_credential_check untouched'
);
select is(
  (select md5(prosrc) from pg_proc where oid = 'atum.host_payment_authority_commit(uuid,uuid,text)'::regprocedure),
  'e8910b478ebde8fd1600aa2312d25cad',
  'host_payment_authority_commit untouched'
);
select is(
  (select md5(prosrc) from pg_proc where oid = 'atum_private.host_payment_authority_core(uuid,uuid,text,uuid,uuid,bigint)'::regprocedure),
  '2a7298f8e10c19c77a3d1f17ba98021f',
  'host_payment_authority_core untouched'
);
select is(
  (select md5(prosrc) from pg_proc where oid = 'atum.agent_runtime_host_account(uuid,uuid,text,uuid,uuid,bigint)'::regprocedure),
  '46bd53684d1873c21845da6b6b392210',
  '0655 agent_runtime_host_account wrapper untouched (preserves company_s2_predecessors.installed_md5)'
);
select is(
  (select md5(prosrc) from pg_proc where oid = 'atum.host_owner_notice(uuid,uuid,text,uuid,uuid,text)'::regprocedure),
  '75646d72593bbc064148dc9b13d9ebc6',
  'host_owner_notice body untouched (inherits single-row host_bridge_binding)'
);

-- ── 2. Partial index shape ──
select ok(
  to_regclass('atum_private.agent_runtime_moving_deadline_idx') is not null,
  'agent_runtime_moving_deadline_idx exists'
);
select is(
  pg_get_indexdef('atum_private.agent_runtime_moving_deadline_idx'::regclass),
  $idx$CREATE INDEX agent_runtime_moving_deadline_idx ON atum_private.agent_runtime USING btree (moving_deadline) WHERE (state = 'moving'::text)$idx$,
  'agent_runtime_moving_deadline_idx matches exact partial index definition'
);

-- ── 3. READ COMMITTED isolation refusal on host_payment_authority ──
select is(
  current_setting('t0670.rc_pa'),
  '25001/payment_authority_isolation_required',
  'host_payment_authority PL/pgSQL preserves REPEATABLE READ isolation guard (25001)'
);

-- ── 4. Predecessor reference helpers in pg_temp ──
create function pg_temp.ref_pre_snapshot(p_computer uuid, p_incarnation uuid, p_digest text)
returns jsonb language plpgsql as $$
declare result jsonb;
begin
  if not exists(select 1 from atum_private.agent_runtime_hosts where computer=p_computer and incarnation=p_incarnation and digest=p_digest) then raise exception 'runtime_host_denied'; end if;
  perform atum.agent_runtime_expire_moves();
  select coalesce(jsonb_agg(to_jsonb(r) order by r.agent),'[]'::jsonb) into result from atum_private.agent_runtime r
  where r.computer=p_computer and r.incarnation=p_incarnation and r.runtime='hermes'
  and (exists(select 1 from atum.principals p where p.id=r.owner and p.kind='human' and p.state='active') or atum_private.company_runtime_eligible(r.owner,r.agent))
  and atum_private.agent_runtime_enrolled(r.owner,r.agent);
  return result;
end $$;

create function pg_temp.ref_snapshot(p_computer uuid, p_incarnation uuid, p_digest text)
returns jsonb language sql as $$
  select coalesce(jsonb_agg(atum_private.s2_native_runtime_scope((row-'ratelimit_override_receipt')||jsonb_build_object(
    'ratelimit_override_applied',atum_private.agent_ratelimit_verified((row->>'agent')::uuid))) order by row->>'agent'),'[]'::jsonb)
  from jsonb_array_elements(pg_temp.ref_pre_snapshot(p_computer,p_incarnation,p_digest)) row
$$;

create function pg_temp.ref_host_bridge_binding(p_computer uuid, p_incarnation uuid, p_digest text, p_owner uuid, p_agent uuid)
returns jsonb language plpgsql as $$
declare r jsonb;
begin
  select value into r from jsonb_array_elements(pg_temp.ref_snapshot(p_computer,p_incarnation,p_digest))
  where value->>'owner'=p_owner::text and value->>'agent'=p_agent::text;
  if r is null then raise exception 'runtime_binding_invalid'; end if;
  return r;
end $$;

create function pg_temp.ref_enrollments() returns jsonb language sql as $$
  select coalesce(jsonb_agg(jsonb_build_object('computer',h.computer,'incarnation',h.incarnation,
  'digest',h.digest,'owners',coalesce((select jsonb_agg(distinct r.owner order by r.owner)
  from atum_private.agent_runtime r where r.computer=h.computer and r.incarnation=h.incarnation
  and r.runtime='hermes' and atum_private.agent_runtime_enrolled(r.owner,r.agent)
  and (exists(select 1 from atum.principals p where p.id=r.owner and p.state='active' and p.kind='human') or atum_private.company_runtime_eligible(r.owner,r.agent))),'[]'::jsonb))
  order by h.computer),'[]'::jsonb) from atum_private.agent_runtime_hosts h
$$;

create function pg_temp.views(p_new boolean) returns jsonb language plpgsql as $$
begin
  return jsonb_build_object(
    'enrollments', case when p_new then atum.agent_runtime_host_enrollments() else pg_temp.ref_enrollments() end,
    'snapshots', (select coalesce(jsonb_object_agg(h.computer::text, case when p_new
      then atum.agent_runtime_host_snapshot(h.computer, h.incarnation, h.digest)
      else pg_temp.ref_snapshot(h.computer, h.incarnation, h.digest) end), '{}'::jsonb)
      from atum_private.agent_runtime_hosts h)
  );
end $$;

-- ── 5. Fixture setup: company hosts + personal host (cloud, placement, unenrolled, foreign host, empty host) ──
\ir fixtures/0467_company_host.seed.sql

select set_config('t.owner', atum.matrix_resolve_principal('https://p0670.invalid', 'P0670OWNER')->>'principal', false);
select atum.matrix_human_user_record(current_setting('t.owner')::uuid, 'https://p0670.invalid', 'P0670OWNER', '@p0670owner:p0670.invalid');
select set_config('t.c1', '67000000-0000-4000-8000-000000000001', false);
select set_config('t.i1', '67000000-0000-4000-8000-000000000002', false);
select set_config('t.c2', '67000000-0000-4000-8000-000000000003', false);
select set_config('t.i2', '67000000-0000-4000-8000-000000000004', false);
select set_config('t.c_empty', '67000000-0000-4000-8000-000000000005', false);
select set_config('t.i_empty', '67000000-0000-4000-8000-000000000006', false);
insert into atum_private.cloud_controllers(id, capacity) values ('67000000-0000-4000-8000-000000000010', 10);
select atum.agent_runtime_host_register(current_setting('t.c1')::uuid, current_setting('t.i1')::uuid, repeat('a', 64));
select atum.agent_runtime_host_register(current_setting('t.c2')::uuid, current_setting('t.i2')::uuid, repeat('b', 64));
select atum.agent_runtime_host_register(current_setting('t.c_empty')::uuid, current_setting('t.i_empty')::uuid, repeat('c', 64));
insert into atum_private.agent_runtime_placement_hosts(computer, capacity, enabled, image, home_root, credential_binding)
  values (current_setting('t.c1')::uuid, 6, true, 'hermes:test', '/agents', 'opaque');

do $$
declare
  o uuid := current_setting('t.owner')::uuid;
  a uuid;
  ex uuid;
  aid uuid;
begin
  for i in 1..6 loop
    if i = 1 then
      a := atum.matrix_assign_agent(o, 'https://p0670.invalid', 'p0670-agent-1', '@p0670a1:p0670.invalid');
    else
      insert into atum.principals(kind) values ('agent') returning id into a;
      insert into atum.matrix_agents(owner, principal, issuer, mas_user, matrix_user)
        values (o, a, 'https://p0670.invalid', 'p0670-agent-' || i, '@p0670a' || i || ':p0670.invalid');
    end if;
    perform set_config('t.a' || i, a::text, false);
    -- Ensure assistant + active definition for host_account tests on a1 & a2.
    if i in (1, 2) then
      select id into aid from atum.assistants where owner_principal = o and principal = a;
      if aid is null then
        insert into atum.assistants(owner_principal, principal, identity_id, display_name, is_default)
          values (o, a, gen_random_uuid(), 'Agent ' || i, i = 1)
          returning id into aid;
      end if;
      insert into atum_private.assistant_definitions(assistant_id, definition)
        values (aid, jsonb_build_object('schema_version', 1, 'model_alias', 'nguyet-thuc', 'soul', 'test-soul-' || i, 'reasoning', null, 'skills', '[]'::jsonb))
        on conflict (assistant_id) do update set definition = excluded.definition;
    end if;
    -- a1, a3, a4, a6 cloud-enrolled; a2 service-policy placement; a5 unenrolled.
    if i in (1, 3, 4, 6) then
      ex := gen_random_uuid();
      insert into atum.matrix_executors(id, owner, agent, device, operation_id, state)
        values (ex, o, a, 'P' || i, gen_random_uuid(), 'active');
      insert into atum_private.cloud_enrollments(owner, agent, kind, executor, controller, request_id, request_hash, disclosure_version, state, trust)
        values (o, a, 'cloud', ex, '67000000-0000-4000-8000-000000000010', gen_random_uuid(), repeat('d', 64), 1, 'active', 'trusted');
    end if;
    insert into atum_private.agent_runtime(agent, owner, runtime, generation, state, desired, computer, incarnation, image, home_root, credential_binding)
      values (
        a, o, 'hermes', 1, 'active', 'running',
        case when i = 6 then current_setting('t.c2')::uuid else current_setting('t.c1')::uuid end,
        case when i = 6 then current_setting('t.i2')::uuid else current_setting('t.i1')::uuid end,
        'hermes:test', '/agents/p' || i, 'opaque'
      );
    if i = 2 then
      insert into atum_private.agent_runtime_placements(agent, owner, computer, disclosure_version, state)
        values (a, o, current_setting('t.c1')::uuid, 1, 'active');
    end if;
  end loop;
end $$;

-- ── 6. Optimization 1: Runtime credential TTL 60s -> 300s, draining cap, immediate revocation ──
do $$
begin
  perform set_config('t.start',
    atum.agent_runtime_start(
      current_setting('t.c1')::uuid,
      current_setting('t.i1')::uuid,
      repeat('a', 64),
      current_setting('t.a1')::uuid,
      'owner',
      1
    )::text, true);
end $$;

select ok(
  (current_setting('t.start')::jsonb->>'expires_at')::timestamptz
    between clock_timestamp() + interval '298 seconds' and clock_timestamp() + interval '301 seconds',
  'agent_runtime_start issues 300s non-draining credential TTL'
);
select ok(
  not (current_setting('t.start')::jsonb->'binding' ?| array['ratelimit_override_receipt', 'ratelimit_override_applied']),
  'agent_runtime_start binding never exposes ratelimit receipt or applied flag'
);
select is(
  pg_temp.err(format(
    'select atum.agent_runtime_start(%L,%L,%L,%L,%L,1)',
    current_setting('t.c1'), current_setting('t.i1'), repeat('f', 64), current_setting('t.a1'), 'owner'
  )),
  'P0001/runtime_host_denied',
  'agent_runtime_start denies wrong host digest with runtime_host_denied'
);
select is(
  pg_temp.err(format(
    'select atum.agent_runtime_start(%L,%L,%L,%L,%L,99)',
    current_setting('t.c1'), current_setting('t.i1'), repeat('a', 64), current_setting('t.a1'), 'owner'
  )),
  '55000/runtime_stale',
  'agent_runtime_start denies stale generation with 55000/runtime_stale'
);

-- Non-draining renew extends TTL to 300s.
do $$
begin
  perform set_config('t.renew',
    atum.agent_runtime_credential_renew(current_setting('t.start')::jsonb->>'credential')::text, true);
end $$;
select ok(
  (current_setting('t.renew')::jsonb->>'expires_at')::timestamptz
    between clock_timestamp() + interval '298 seconds' and clock_timestamp() + interval '301 seconds',
  'agent_runtime_credential_renew extends non-draining credential to 300s'
);
select ok(
  not (current_setting('t.renew')::jsonb ? 'credential'),
  'agent_runtime_credential_renew never mints or echoes a new credential token'
);

-- Draining renew stays strictly capped at moving_deadline (< 300s).
savepoint before_drain_ttl;
select set_config('t.drain_deadline', (clock_timestamp() + interval '45 seconds')::text, true);
update atum_private.agent_runtime
  set state = 'moving', desired = 'draining', handover = gen_random_uuid(),
      target_runtime = 'controller', moving_deadline = current_setting('t.drain_deadline')::timestamptz
  where agent = current_setting('t.a1')::uuid;
do $$
begin
  perform set_config('t.drain_renew',
    atum.agent_runtime_credential_renew(current_setting('t.start')::jsonb->>'credential')::text, true);
end $$;
select is(
  (current_setting('t.drain_renew')::jsonb->>'expires_at')::timestamptz,
  current_setting('t.drain_deadline')::timestamptz,
  'draining renewal stays strictly capped at moving_deadline (not stretched to 300s)'
);
rollback to savepoint before_drain_ttl;
release savepoint before_drain_ttl;

-- Immediate revocation despite ~300s remaining TTL: generation bump, desired=stopped, incarnation rotate, owner suspend.
savepoint before_revoke_gen;
update atum_private.agent_runtime set generation = generation + 1 where agent = current_setting('t.a1')::uuid;
select is(
  pg_temp.err(format('select atum.agent_runtime_credential_check(%L)', current_setting('t.start')::jsonb->>'credential')),
  '55000/runtime_stale',
  'generation bump immediately revokes 300s credential on check'
);
select is(
  pg_temp.err(format('select atum.agent_runtime_credential_renew(%L)', current_setting('t.start')::jsonb->>'credential')),
  '55000/runtime_stale',
  'generation bump immediately revokes 300s credential on renew'
);
rollback to savepoint before_revoke_gen;
release savepoint before_revoke_gen;

savepoint before_revoke_stop;
update atum_private.agent_runtime set desired = 'stopped' where agent = current_setting('t.a1')::uuid;
select is(
  pg_temp.err(format('select atum.agent_runtime_credential_check(%L)', current_setting('t.start')::jsonb->>'credential')),
  '55000/runtime_stale',
  'desired=stopped immediately revokes 300s credential'
);
rollback to savepoint before_revoke_stop;
release savepoint before_revoke_stop;

savepoint before_revoke_inc;
select atum.agent_runtime_host_register(current_setting('t.c1')::uuid, gen_random_uuid(), repeat('a', 64));
select is(
  pg_temp.err(format('select atum.agent_runtime_credential_check(%L)', current_setting('t.start')::jsonb->>'credential')),
  'P0001/runtime_stale',
  'host incarnation rotation immediately revokes 300s credential'
);
rollback to savepoint before_revoke_inc;
release savepoint before_revoke_inc;

savepoint before_revoke_suspend;
update atum.principals set state = 'suspended' where id = current_setting('t.owner')::uuid;
select is(
  pg_temp.err(format('select atum.agent_runtime_credential_check(%L)', current_setting('t.start')::jsonb->>'credential')),
  'P0001/matrix_denied',
  'owner suspension immediately revokes 300s credential'
);
rollback to savepoint before_revoke_suspend;
release savepoint before_revoke_suspend;

-- ── 7. Optimization 2: host_payment_authority PL/pgSQL parity under REPEATABLE READ ──
select is(
  atum.host_payment_authority(
    current_setting('t.c1')::uuid, current_setting('t.i1')::uuid, repeat('a', 64),
    current_setting('t.owner')::uuid, current_setting('t.a1')::uuid, 1
  ),
  atum_private.host_payment_authority_core(
    current_setting('t.c1')::uuid, current_setting('t.i1')::uuid, repeat('a', 64),
    current_setting('t.owner')::uuid, current_setting('t.a1')::uuid, 1
  ),
  'host_payment_authority PL/pgSQL matches host_payment_authority_core byte-for-byte (valid personal agent)'
);
select is(
  pg_temp.err(format(
    'select atum.host_payment_authority(%L,%L,%L,%L,%L,99)',
    current_setting('t.c1'), current_setting('t.i1'), repeat('a', 64), current_setting('t.owner'), current_setting('t.a1')
  )),
  'P0001/runtime_binding_invalid',
  'host_payment_authority rejects wrong generation with runtime_binding_invalid'
);
select is(
  pg_temp.err(format(
    'select atum.host_payment_authority(%L,%L,%L,%L,%L,1)',
    current_setting('t.c1'), current_setting('t.i1'), repeat('f', 64), current_setting('t.owner'), current_setting('t.a1')
  )),
  'P0001/runtime_host_denied',
  'host_payment_authority rejects wrong digest with runtime_host_denied'
);

-- ── 8. Optimization 3: host_bridge_binding, host_owner_notice, host_account chain parity ──
-- 8a. Personal cloud agent (a1) & placement agent (a2) & company agent parity vs predecessor snapshot filter.
select is(
  atum_private.host_bridge_binding(current_setting('t.c1')::uuid, current_setting('t.i1')::uuid, repeat('a', 64), current_setting('t.owner')::uuid, current_setting('t.a1')::uuid),
  pg_temp.ref_host_bridge_binding(current_setting('t.c1')::uuid, current_setting('t.i1')::uuid, repeat('a', 64), current_setting('t.owner')::uuid, current_setting('t.a1')::uuid),
  'host_bridge_binding matches predecessor byte-for-byte on personal cloud agent'
);
select is(
  atum_private.host_bridge_binding(current_setting('t.c1')::uuid, current_setting('t.i1')::uuid, repeat('a', 64), current_setting('t.owner')::uuid, current_setting('t.a2')::uuid),
  pg_temp.ref_host_bridge_binding(current_setting('t.c1')::uuid, current_setting('t.i1')::uuid, repeat('a', 64), current_setting('t.owner')::uuid, current_setting('t.a2')::uuid),
  'host_bridge_binding matches predecessor byte-for-byte on placement agent'
);
select ok(
  (select bool_and(
    atum_private.host_bridge_binding(r.computer, r.incarnation, h.digest, r.owner, r.agent)
    = pg_temp.ref_host_bridge_binding(r.computer, r.incarnation, h.digest, r.owner, r.agent)
   )
   from atum_private.agent_runtime r
   join atum_private.agent_runtime_hosts h using (computer, incarnation)
   where r.owner = current_setting('d0.company')::uuid),
  'host_bridge_binding matches predecessor byte-for-byte on all company runtime rows'
);

-- 8b. Exact error parity on host_bridge_binding: wrong host, unenrolled, unknown, wrong owner, wrong host for agent.
select is(
  pg_temp.err(format('select atum_private.host_bridge_binding(%L,%L,%L,%L,%L)', current_setting('t.c1'), current_setting('t.i1'), repeat('f', 64), current_setting('t.owner'), current_setting('t.a1'))),
  pg_temp.err(format('select pg_temp.ref_host_bridge_binding(%L,%L,%L,%L,%L)', current_setting('t.c1'), current_setting('t.i1'), repeat('f', 64), current_setting('t.owner'), current_setting('t.a1'))),
  'wrong digest with target owner/agent raises identical runtime_host_denied'
);
select is(
  pg_temp.err(format('select atum_private.host_bridge_binding(%L,%L,%L,null,null)', current_setting('t.c1'), current_setting('t.i1'), repeat('f', 64))),
  'P0001/runtime_host_denied',
  'wrong digest with null owner/agent fails closed on host authentication first'
);
select is(
  pg_temp.err(format('select atum_private.host_bridge_binding(%L,%L,%L,%L,%L)', current_setting('t.c1'), current_setting('t.i1'), repeat('a', 64), current_setting('t.owner'), current_setting('t.a5'))),
  pg_temp.err(format('select pg_temp.ref_host_bridge_binding(%L,%L,%L,%L,%L)', current_setting('t.c1'), current_setting('t.i1'), repeat('a', 64), current_setting('t.owner'), current_setting('t.a5'))),
  'unenrolled agent raises identical runtime_binding_invalid'
);
select is(
  pg_temp.err(format('select atum_private.host_bridge_binding(%L,%L,%L,%L,%L)', current_setting('t.c1'), current_setting('t.i1'), repeat('a', 64), current_setting('t.owner'), gen_random_uuid())),
  pg_temp.err(format('select pg_temp.ref_host_bridge_binding(%L,%L,%L,%L,%L)', current_setting('t.c1'), current_setting('t.i1'), repeat('a', 64), current_setting('t.owner'), gen_random_uuid())),
  'unknown agent raises identical runtime_binding_invalid'
);
select is(
  pg_temp.err(format('select atum_private.host_bridge_binding(%L,%L,%L,%L,%L)', current_setting('t.c1'), current_setting('t.i1'), repeat('a', 64), gen_random_uuid(), current_setting('t.a1'))),
  pg_temp.err(format('select pg_temp.ref_host_bridge_binding(%L,%L,%L,%L,%L)', current_setting('t.c1'), current_setting('t.i1'), repeat('a', 64), gen_random_uuid(), current_setting('t.a1'))),
  'foreign owner raises identical runtime_binding_invalid'
);
select is(
  pg_temp.err(format('select atum_private.host_bridge_binding(%L,%L,%L,%L,%L)', current_setting('t.c1'), current_setting('t.i1'), repeat('a', 64), current_setting('t.owner'), current_setting('t.a6'))),
  pg_temp.err(format('select pg_temp.ref_host_bridge_binding(%L,%L,%L,%L,%L)', current_setting('t.c1'), current_setting('t.i1'), repeat('a', 64), current_setting('t.owner'), current_setting('t.a6'))),
  'agent on another host raises identical runtime_binding_invalid'
);
select is(
  pg_temp.err(format('select atum_private.host_bridge_binding(%L,%L,%L,null,%L)', current_setting('t.c1'), current_setting('t.i1'), repeat('a', 64), current_setting('t.a1'))),
  pg_temp.err(format('select pg_temp.ref_host_bridge_binding(%L,%L,%L,null,%L)', current_setting('t.c1'), current_setting('t.i1'), repeat('a', 64), current_setting('t.a1'))),
  'null owner with valid host raises identical runtime_binding_invalid'
);

-- 8c. host_owner_notice valid & denied paths.
select is(
  atum.host_owner_notice(current_setting('t.c1')::uuid, current_setting('t.i1')::uuid, repeat('a', 64), current_setting('t.owner')::uuid, current_setting('t.a1')::uuid, null),
  '{"state":"none"}'::jsonb,
  'host_owner_notice succeeds via single-row host_bridge_binding'
);
select is(
  pg_temp.err(format('select atum.host_owner_notice(%L,%L,%L,%L,%L,null)', current_setting('t.c1'), current_setting('t.i1'), repeat('f', 64), current_setting('t.owner'), current_setting('t.a1'))),
  'P0001/runtime_host_denied',
  'host_owner_notice denies wrong host digest'
);
select is(
  pg_temp.err(format('select atum.host_owner_notice(%L,%L,%L,%L,%L,null)', current_setting('t.c1'), current_setting('t.i1'), repeat('a', 64), current_setting('t.owner'), current_setting('t.a5'))),
  'P0001/runtime_binding_invalid',
  'host_owner_notice denies unenrolled agent'
);

-- 8d. agent_runtime_host_account chain (personal cloud + placement + wrong generation + wrong host + company).
select is(
  atum.agent_runtime_host_account(current_setting('t.c1')::uuid, current_setting('t.i1')::uuid, repeat('a', 64), current_setting('t.owner')::uuid, current_setting('t.a1')::uuid, 1)->>'agentPrincipal',
  current_setting('t.a1'),
  'agent_runtime_host_account personal cloud path succeeds via single-row host_bridge_binding'
);
select is(
  atum.agent_runtime_host_account(current_setting('t.c1')::uuid, current_setting('t.i1')::uuid, repeat('a', 64), current_setting('t.owner')::uuid, current_setting('t.a2')::uuid, 1)->>'agentPrincipal',
  current_setting('t.a2'),
  'agent_runtime_host_account personal placement path succeeds via single-row host_bridge_binding'
);
select is(
  pg_temp.err(format('select atum.agent_runtime_host_account(%L,%L,%L,%L,%L,99)', current_setting('t.c1'), current_setting('t.i1'), repeat('a', 64), current_setting('t.owner'), current_setting('t.a1'))),
  'P0001/runtime_binding_invalid',
  'agent_runtime_host_account denies wrong generation'
);
select is(
  pg_temp.err(format('select atum.agent_runtime_host_account(%L,%L,%L,%L,%L,null)', current_setting('t.c1'), current_setting('t.i1'), repeat('a', 64), current_setting('t.owner'), current_setting('t.a1'))),
  'P0001/runtime_binding_invalid',
  'agent_runtime_host_account denies null generation'
);
select is(
  pg_temp.err(format('select atum.agent_runtime_host_account(%L,%L,%L,%L,%L,1)', current_setting('t.c1'), current_setting('t.i1'), repeat('f', 64), current_setting('t.owner'), current_setting('t.a1'))),
  'P0001/runtime_host_denied',
  'agent_runtime_host_account denies wrong host digest'
);

-- ── 9. Optimization 4: Set-based enrollments + idle-safe pre_snapshot parity matrix (S0..S8) ──
-- S0: baseline (personal cloud, placement, unenrolled, foreign host, empty host, company hosts).
select is(pg_temp.views(true), pg_temp.views(false), 'S0 baseline: 0670 enrollments & snapshots equal predecessor byte-for-byte');
select is(
  (select e->'owners' from jsonb_array_elements(atum.agent_runtime_host_enrollments()) e where e->>'computer' = current_setting('t.c_empty')),
  '[]'::jsonb,
  'S0 empty host remains listed with owners=[]'
);

-- S1: verified vs mismatched ratelimit receipts (snapshot + host_bridge_binding).
update atum_private.agent_runtime set ratelimit_override_receipt = jsonb_build_object(
  'matrix_user', '@p0670a1:p0670.invalid',
  'override', '{"messages_per_second":0,"burst_count":0}'::jsonb,
  'cleanup', 'complete'
) where agent = current_setting('t.a1')::uuid;
update atum_private.agent_runtime set ratelimit_override_receipt = jsonb_build_object(
  'matrix_user', '@other:p0670.invalid',
  'override', '{"messages_per_second":0,"burst_count":0}'::jsonb,
  'cleanup', 'complete'
) where agent = current_setting('t.a3')::uuid;
select is(pg_temp.views(true), pg_temp.views(false), 'S1 receipts: 0670 equals predecessor');
select is(
  atum_private.host_bridge_binding(current_setting('t.c1')::uuid, current_setting('t.i1')::uuid, repeat('a', 64), current_setting('t.owner')::uuid, current_setting('t.a1')::uuid),
  pg_temp.ref_host_bridge_binding(current_setting('t.c1')::uuid, current_setting('t.i1')::uuid, repeat('a', 64), current_setting('t.owner')::uuid, current_setting('t.a1')::uuid),
  'S1 host_bridge_binding verified receipt parity'
);
select is(
  atum_private.host_bridge_binding(current_setting('t.c1')::uuid, current_setting('t.i1')::uuid, repeat('a', 64), current_setting('t.owner')::uuid, current_setting('t.a3')::uuid),
  pg_temp.ref_host_bridge_binding(current_setting('t.c1')::uuid, current_setting('t.i1')::uuid, repeat('a', 64), current_setting('t.owner')::uuid, current_setting('t.a3')::uuid),
  'S1 host_bridge_binding mismatched receipt parity'
);

-- S2: revoked cloud enrollment & revoked placement.
update atum_private.cloud_enrollments set state = 'revoked' where agent = current_setting('t.a3')::uuid;
update atum_private.agent_runtime_placements set state = 'revoked' where agent = current_setting('t.a2')::uuid;
select is(pg_temp.views(true), pg_temp.views(false), 'S2 revocation: 0670 equals predecessor');
select is(
  pg_temp.err(format('select atum_private.host_bridge_binding(%L,%L,%L,%L,%L)', current_setting('t.c1'), current_setting('t.i1'), repeat('a', 64), current_setting('t.owner'), current_setting('t.a2'))),
  'P0001/runtime_binding_invalid',
  'S2 host_bridge_binding rejects revoked placement'
);
select is(
  pg_temp.err(format('select atum_private.host_bridge_binding(%L,%L,%L,%L,%L)', current_setting('t.c1'), current_setting('t.i1'), repeat('a', 64), current_setting('t.owner'), current_setting('t.a3'))),
  'P0001/runtime_binding_invalid',
  'S2 host_bridge_binding rejects revoked cloud enrollment'
);

-- S3: recovery_needed trust & non-hermes runtime.
update atum_private.cloud_enrollments set trust = 'recovery_needed' where agent = current_setting('t.a4')::uuid;
update atum_private.agent_runtime set runtime = 'controller' where agent = current_setting('t.a1')::uuid;
select is(pg_temp.views(true), pg_temp.views(false), 'S3 trust & runtime: 0670 equals predecessor');
select is(
  pg_temp.err(format('select atum_private.host_bridge_binding(%L,%L,%L,%L,%L)', current_setting('t.c1'), current_setting('t.i1'), repeat('a', 64), current_setting('t.owner'), current_setting('t.a4'))),
  'P0001/runtime_binding_invalid',
  'S3 host_bridge_binding rejects recovery_needed trust'
);
select is(
  pg_temp.err(format('select atum_private.host_bridge_binding(%L,%L,%L,%L,%L)', current_setting('t.c1'), current_setting('t.i1'), repeat('a', 64), current_setting('t.owner'), current_setting('t.a1'))),
  'P0001/runtime_binding_invalid',
  'S3 host_bridge_binding rejects non-hermes runtime'
);
update atum_private.cloud_enrollments set trust = 'trusted' where agent = current_setting('t.a4')::uuid;
update atum_private.agent_runtime set runtime = 'hermes' where agent = current_setting('t.a1')::uuid;

-- S4: suspended human owner disappears from enrollments, snapshot, host_bridge_binding, and host_account.
update atum.principals set state = 'suspended' where id = current_setting('t.owner')::uuid;
select is(pg_temp.views(true), pg_temp.views(false), 'S4 suspended owner: 0670 equals predecessor');
select is(
  pg_temp.err(format('select atum_private.host_bridge_binding(%L,%L,%L,%L,%L)', current_setting('t.c1'), current_setting('t.i1'), repeat('a', 64), current_setting('t.owner'), current_setting('t.a1'))),
  'P0001/runtime_binding_invalid',
  'S4 host_bridge_binding rejects suspended owner'
);
select is(
  pg_temp.err(format('select atum.agent_runtime_host_account(%L,%L,%L,%L,%L,1)', current_setting('t.c1'), current_setting('t.i1'), repeat('a', 64), current_setting('t.owner'), current_setting('t.a1'))),
  'P0001/runtime_binding_invalid',
  'S4 agent_runtime_host_account rejects suspended owner'
);
update atum.principals set state = 'active' where id = current_setting('t.owner')::uuid;

-- S5: stopped company keeps scope; personal agent under company owner is denied.
update atum_private.agent_runtime set desired = 'stopped' where owner = current_setting('d0.company')::uuid;
select is(pg_temp.views(true), pg_temp.views(false), 'S5 stopped company: 0670 equals predecessor');
select is(
  pg_temp.err(format('select atum_private.host_bridge_binding(%L,%L,%L,%L,%L)', current_setting('t.c1'), current_setting('t.i1'), repeat('a', 64), current_setting('d0.company'), current_setting('t.a1'))),
  'P0001/runtime_binding_invalid',
  'S5 personal agent cannot bind under company owner'
);

-- S6: overdue move expiry works identically via BOTH ratelimit_pre_host_snapshot AND host_bridge_binding.
savepoint before_s6_snap;
update atum_private.agent_runtime
  set state = 'moving', handover = gen_random_uuid(), target_runtime = 'controller',
      moving_deadline = clock_timestamp() - interval '1 second'
  where agent = current_setting('t.a4')::uuid;
select is(
  (select jsonb_agg(x->>'state') from jsonb_array_elements(
    atum.agent_runtime_host_snapshot(current_setting('t.c1')::uuid, current_setting('t.i1')::uuid, repeat('a', 64))
  ) x where x->>'agent' = current_setting('t.a4')),
  '["active"]'::jsonb,
  'S6a guarded snapshot expires overdue move before reading'
);
select is(
  (select (state, desired, generation, handover) from atum_private.agent_runtime where agent = current_setting('t.a4')::uuid)::text,
  '(active,stopped,2,)',
  'S6a snapshot expiry bumps generation and stops runtime'
);
rollback to savepoint before_s6_snap;
release savepoint before_s6_snap;

savepoint before_s6_binding;
update atum_private.agent_runtime
  set state = 'moving', handover = gen_random_uuid(), target_runtime = 'controller',
      moving_deadline = clock_timestamp() - interval '1 second'
  where agent = current_setting('t.a4')::uuid;
select is(
  atum_private.host_bridge_binding(current_setting('t.c1')::uuid, current_setting('t.i1')::uuid, repeat('a', 64), current_setting('t.owner')::uuid, current_setting('t.a4')::uuid)->>'state',
  'active',
  'S6b single-row host_bridge_binding expires overdue move before reading'
);
select is(
  (select (state, desired, generation, handover) from atum_private.agent_runtime where agent = current_setting('t.a4')::uuid)::text,
  '(active,stopped,2,)',
  'S6b host_bridge_binding expiry bumps generation and stops runtime'
);
rollback to savepoint before_s6_binding;
release savepoint before_s6_binding;

-- S7: host authentication failures on snapshot.
select is(
  pg_temp.err(format('select atum.agent_runtime_host_snapshot(%L,%L,%L)', current_setting('t.c1'), current_setting('t.i1'), repeat('z', 64))),
  'P0001/runtime_host_denied',
  'S7 wrong digest denied'
);
select is(
  pg_temp.err(format('select atum.agent_runtime_host_snapshot(%L,%L,%L)', current_setting('t.c1'), gen_random_uuid(), repeat('a', 64))),
  'P0001/runtime_host_denied',
  'S7 stale incarnation denied'
);
select is(
  pg_temp.err('select atum.agent_runtime_host_snapshot(null,null,null)'),
  'P0001/runtime_host_denied',
  'S7 null host denied'
);

-- S8: host reincarnation excludes old-incarnation bindings identically.
select atum.agent_runtime_host_register(current_setting('t.c1')::uuid, '67000000-0000-4000-8000-000000000099', repeat('a', 64));
select is(pg_temp.views(true), pg_temp.views(false), 'S8 host reincarnation: 0670 equals predecessor');

select * from finish();
rollback;
