\set ON_ERROR_STOP on
-- 0634 (S1b): bounded rotating paging for atum.host_drain_poll + guarded rollback.
-- Covers: shape/ACLs/0633 compatibility, <=32 byte equality with 0463 and 0 cursor
-- writes, 6 failures + request 7, 32 failures & legacy pending + request 33, Astra R3
-- equal-microsecond tuple-marker fix, worst-case 4-slot rotation (K=11 in 3 polls,
-- K=99 in 25 polls = ceil(K/4)), P2 active-drain visibility, per-host isolation,
-- and guarded rollback refusal & clean restoration to 0463.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(49);

-- 1. Shape, security, ACLs, and 0633 compatibility.
select ok(to_regprocedure('atum.host_drain_poll(uuid,uuid,text,uuid)') is not null, 'the 0463 poll signature is kept');
select is((select count(*)::int from pg_proc where proname='host_drain_poll' and pronamespace='atum'::regnamespace), 1, 'no poll overload is added');
select ok((select prosecdef and proconfig=array['search_path=pg_catalog, pg_temp'] from pg_proc
  where oid='atum.host_drain_poll(uuid,uuid,text,uuid)'::regprocedure), 'poll is security definer with pinned search_path');
select ok(has_function_privilege('service_role','atum.host_drain_poll(uuid,uuid,text,uuid)','EXECUTE'), 'service_role keeps poll execute');
select ok(not has_function_privilege('anon','atum.host_drain_poll(uuid,uuid,text,uuid)','EXECUTE')
  and not has_function_privilege('authenticated','atum.host_drain_poll(uuid,uuid,text,uuid)','EXECUTE'), 'anon and authenticated denied poll execute');
select ok(not exists(select 1 from pg_proc p, aclexplode(p.proacl) x
  where p.oid='atum.host_drain_poll(uuid,uuid,text,uuid)'::regprocedure and x.grantee=0), 'no PUBLIC poll grant');
select is((select md5(prosrc) from pg_proc where oid='atum.host_drain_poll(uuid,uuid,text,uuid)'::regprocedure),
  '2f61826f8bbbd7512829f2241778784e', 'installed poll body matches exact 0634 md5');

select ok((select c.relrowsecurity from pg_class c join pg_namespace n on n.oid=c.relnamespace
  where n.nspname='atum_private' and c.relname='owner_drain_cursors'), 'owner_drain_cursors exists with RLS enabled');
select ok(
  not has_table_privilege('anon','atum_private.owner_drain_cursors','SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('authenticated','atum_private.owner_drain_cursors','SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('service_role','atum_private.owner_drain_cursors','SELECT,INSERT,UPDATE,DELETE'),
  'anon, authenticated, and service_role have no privileges on owner_drain_cursors');
select ok(not exists(select 1 from pg_class c join pg_namespace n on n.oid=c.relnamespace,
  aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) x
  where n.nspname='atum_private' and c.relname='owner_drain_cursors' and x.grantee=0),
  'no PUBLIC privilege on owner_drain_cursors');
select ok(
  exists(select 1 from pg_constraint
    where conrelid='atum_private.owner_drain_cursors'::regclass
      and conname='owner_drain_cursors_drain_fkey'
      and contype='f' and confrelid='atum_private.owner_drains'::regclass and confdeltype='c')
  and to_regclass('atum_private.owner_drain_cursors_drain_idx') is not null,
  'owner_drain_cursors has ON DELETE CASCADE FK to owner_drains with supporting index');

select is((select md5(prosrc) from pg_proc where oid='atum.host_drain_ack(uuid,uuid,text,uuid,uuid,text,jsonb,text)'::regprocedure),
  'f535014b30eae42c46bf89ed3f05bddf', '0633 host_drain_ack body is unchanged');
select ok((select prosecdef and proconfig=array['search_path=pg_catalog, pg_temp'] from pg_proc
  where oid='atum.host_drain_ack(uuid,uuid,text,uuid,uuid,text,jsonb,text)'::regprocedure)
  and has_function_privilege('service_role','atum.host_drain_ack(uuid,uuid,text,uuid,uuid,text,jsonb,text)','EXECUTE')
  and not has_function_privilege('anon','atum.host_drain_ack(uuid,uuid,text,uuid,uuid,text,jsonb,text)','EXECUTE')
  and not has_function_privilege('authenticated','atum.host_drain_ack(uuid,uuid,text,uuid,uuid,text,jsonb,text)','EXECUTE')
  and not exists(select 1 from pg_proc p, aclexplode(p.proacl) x
    where p.oid='atum.host_drain_ack(uuid,uuid,text,uuid,uuid,text,jsonb,text)'::regprocedure and x.grantee=0),
  '0633 host_drain_ack preserves security definer, search_path, and ACLs');
select ok(
  (select md5(prosrc) from pg_proc where oid='atum.host_drain_status(uuid,uuid,text)'::regprocedure)='a08359f5ee3cc7ede00f9924865a1bd9'
  and (select md5(prosrc) from pg_proc where oid='atum.host_drain_request(uuid,uuid,jsonb,integer)'::regprocedure)='2e4cfcf9a9d833f8a3cd62f4d029f9a3',
  '0463 host_drain_status and host_drain_request bodies are unchanged');

-- Reference 0463 poll body for exact comparison.
create function pg_temp.ref_poll(p_computer uuid,p_incarnation uuid,p_digest text,p_owner uuid) returns jsonb
language plpgsql set search_path=pg_catalog,pg_temp as $$
declare r record; result jsonb:='[]'; status jsonb;
begin
 perform atum.agent_runtime_host_snapshot(p_computer,p_incarnation,p_digest);
 for r in select d.request,h.bindings from atum_private.owner_drains d join atum_private.owner_drain_hosts h using(owner,request)
 where d.owner=p_owner and h.computer=p_computer and h.incarnation=p_incarnation
 and (not d.resume_requested or h.resume_state<>'resumed') order by d.created_at limit 32 loop
  status:=atum.host_drain_status(p_owner,r.request);
  result:=result||jsonb_build_array(jsonb_build_object('owner',p_owner,'requestId',r.request,
    'state',status->'state','resume_requested',status->'resume_requested','deadline_at',status->'deadline_at',
    'computer',p_computer,'incarnation',p_incarnation,'bindings',r.bindings));
 end loop;
 return result;
end $$;
select is((select md5(prosrc) from pg_proc where oid='pg_temp.ref_poll(uuid,uuid,text,uuid)'::regprocedure),
  '5b26f9a9b9f309967b3f51efade16865', 'reference 0463 poll matches exact 0463 md5');

-- Synthetic hosts and helpers.
select from atum.agent_runtime_host_register('46340000-0000-4000-8000-000000000001','46340000-0000-4000-8000-000000000002',repeat('a',64));
select from atum.agent_runtime_host_register('46340000-0000-4000-8000-000000000003','46340000-0000-4000-8000-000000000004',repeat('b',64));

select throws_ok(
  $$select atum.host_drain_poll('46340000-0000-4000-8000-000000000001','46340000-0000-4000-8000-000000000002','wrong',gen_random_uuid())$$,
  'P0001','runtime_host_denied','wrong host digest is refused');

create function pg_temp.req_uuid(seq int) returns uuid language sql immutable as $$
  select ('46341000-0000-4000-8000-' || lpad(to_hex(seq), 12, '0'))::uuid $$;

create function pg_temp.add_row(
  p_owner uuid,
  p_req uuid,
  p_created_at timestamptz,
  p_kind text, -- 'active' | 'failed' | 'legacy_pending' | 'unacked_release'
  p_computer uuid default '46340000-0000-4000-8000-000000000001',
  p_incarnation uuid default '46340000-0000-4000-8000-000000000002',
  p_agent uuid default '46342000-0000-4000-8000-000000000001'
) returns void language plpgsql as $$
declare
  b jsonb := jsonb_build_array(jsonb_build_object(
    'owner',p_owner,'agent',p_agent,'computer',p_computer,'incarnation',p_incarnation,'generation',1,'desired','running'));
  t jsonb := jsonb_build_array(jsonb_build_object(
    'owner',p_owner,'computer',p_computer,'incarnation',p_incarnation,'bindings',b));
  d_rep jsonb := jsonb_build_object(p_agent::text, jsonb_build_object('agent',p_agent,'generation',1,'state','drained'));
  f_rep jsonb := jsonb_build_object(p_agent::text, jsonb_build_object('agent',p_agent,'generation',1,'state','failed'));
begin
  insert into atum_private.owner_drains(owner,request,targets,state,resume_requested,deadline_at,created_at)
  values(
    p_owner, p_req, t,
    case when p_kind='active' then 'drained' else 'drained' end,
    p_kind <> 'active',
    now() + interval '1 hour',
    p_created_at
  );
  insert into atum_private.owner_drain_hosts(owner,request,computer,incarnation,bindings,drain_state,resume_state,drain_reports,resume_reports)
  values(
    p_owner, p_req, p_computer, p_incarnation, b,
    case when p_kind in ('failed','legacy_pending') then 'drained' else 'pending' end,
    case when p_kind='failed' then 'failed' else 'pending' end,
    case when p_kind in ('failed','legacy_pending') then d_rep else '{}'::jsonb end,
    case when p_kind='failed' then f_rep else '{}'::jsonb end
  );
end $$;

create function pg_temp.poll_ids(
  p_owner uuid,
  p_computer uuid default '46340000-0000-4000-8000-000000000001',
  p_incarnation uuid default '46340000-0000-4000-8000-000000000002',
  p_digest text default repeat('a',64)
) returns uuid[] language sql as $$
  select coalesce(array_agg((e->>'requestId')::uuid order by ord), '{}'::uuid[])
  from jsonb_array_elements(atum.host_drain_poll(p_computer,p_incarnation,p_digest,p_owner)) with ordinality as x(e,ord) $$;

create function pg_temp.cursor_count(p_owner uuid) returns int language sql as $$
  select count(*)::int from atum_private.owner_drain_cursors where owner=p_owner $$;

-- Check exact 8-key reply shape.
do $$
declare o uuid := gen_random_uuid(); r jsonb; keys text[];
begin
  perform pg_temp.add_row(o, pg_temp.req_uuid(1), '2026-12-13 00:00:01+00', 'active');
  r := atum.host_drain_poll('46340000-0000-4000-8000-000000000001','46340000-0000-4000-8000-000000000002',repeat('a',64),o);
  select array_agg(k order by k) into keys from jsonb_object_keys(r->0) k;
  perform set_config('t.keys', array_to_string(keys, ','), true);
end $$;
select is(current_setting('t.keys'),
  'bindings,computer,deadline_at,incarnation,owner,requestId,resume_requested,state',
  'reply object keeps the exact 8-key wire contract');

-- 2. <= 32 unresolved rows: byte-identical to 0463, 0 cursor rows written.
do $$
declare
  o0 uuid := gen_random_uuid();
  o1a uuid := gen_random_uuid();
  o1f uuid := gen_random_uuid();
  o6f uuid := gen_random_uuid();
  o6p uuid := gen_random_uuid();
  o32 uuid := gen_random_uuid();
  o6_7 uuid := gen_random_uuid();
  o6p_7 uuid := gen_random_uuid();
  t0 timestamptz := '2026-12-13 01:00:00+00';
  c uuid := '46340000-0000-4000-8000-000000000001';
  inc uuid := '46340000-0000-4000-8000-000000000002';
  dig text := repeat('a',64);
  ok_6f boolean := true; ok_6p boolean := true; ok_32 boolean := true;
  ok_6_7 boolean := true; ok_6p_7 boolean := true;
  p_new text; p_ref text;
begin
  -- 0 rows
  p_new := atum.host_drain_poll(c,inc,dig,o0)::text;
  p_ref := pg_temp.ref_poll(c,inc,dig,o0)::text;
  perform set_config('t.q0', (p_new = '[]' and p_new = p_ref and pg_temp.cursor_count(o0) = 0)::text, true);

  -- 1 active row
  perform pg_temp.add_row(o1a, pg_temp.req_uuid(1), t0, 'active');
  p_new := atum.host_drain_poll(c,inc,dig,o1a)::text;
  p_ref := pg_temp.ref_poll(c,inc,dig,o1a)::text;
  perform set_config('t.q1a', (p_new = p_ref and pg_temp.cursor_count(o1a) = 0)::text, true);

  -- 1 failed row
  perform pg_temp.add_row(o1f, pg_temp.req_uuid(1), t0, 'failed');
  p_new := atum.host_drain_poll(c,inc,dig,o1f)::text;
  p_ref := pg_temp.ref_poll(c,inc,dig,o1f)::text;
  perform set_config('t.q1f', (p_new = p_ref and pg_temp.cursor_count(o1f) = 0)::text, true);

  -- 6 unchanged failures (20 polls)
  for i in 1..6 loop perform pg_temp.add_row(o6f, pg_temp.req_uuid(i), t0 + make_interval(secs => i), 'failed'); end loop;
  p_ref := pg_temp.ref_poll(c,inc,dig,o6f)::text;
  for k in 1..20 loop
    if atum.host_drain_poll(c,inc,dig,o6f)::text <> p_ref then ok_6f := false; end if;
  end loop;
  perform set_config('t.q6f', (ok_6f and pg_temp.cursor_count(o6f) = 0)::text, true);

  -- 6 legacy pending (20 polls)
  for i in 1..6 loop perform pg_temp.add_row(o6p, pg_temp.req_uuid(i), t0 + make_interval(secs => i), 'legacy_pending'); end loop;
  p_ref := pg_temp.ref_poll(c,inc,dig,o6p)::text;
  for k in 1..20 loop
    if atum.host_drain_poll(c,inc,dig,o6p)::text <> p_ref then ok_6p := false; end if;
  end loop;
  perform set_config('t.q6p', (ok_6p and pg_temp.cursor_count(o6p) = 0)::text, true);

  -- 32 unchanged failures (10 polls)
  for i in 1..32 loop perform pg_temp.add_row(o32, pg_temp.req_uuid(i), t0 + make_interval(secs => i), 'failed'); end loop;
  p_ref := pg_temp.ref_poll(c,inc,dig,o32)::text;
  for k in 1..10 loop
    if atum.host_drain_poll(c,inc,dig,o32)::text <> p_ref then ok_32 := false; end if;
  end loop;
  perform set_config('t.q32', (ok_32 and pg_temp.cursor_count(o32) = 0)::text, true);

  -- 6 unchanged failures + request 7 (active)
  for i in 1..6 loop perform pg_temp.add_row(o6_7, pg_temp.req_uuid(i), t0 + make_interval(secs => i), 'failed'); end loop;
  perform pg_temp.add_row(o6_7, pg_temp.req_uuid(7), t0 + interval '7 seconds', 'active');
  p_ref := pg_temp.ref_poll(c,inc,dig,o6_7)::text;
  for k in 1..20 loop
    p_new := atum.host_drain_poll(c,inc,dig,o6_7)::text;
    if p_new <> p_ref or jsonb_array_length(p_new::jsonb) <> 7 then ok_6_7 := false; end if;
  end loop;
  perform set_config('t.q6_7', (ok_6_7 and pg_temp.cursor_count(o6_7) = 0)::text, true);

  -- 6 legacy pending + request 7 (active)
  for i in 1..6 loop perform pg_temp.add_row(o6p_7, pg_temp.req_uuid(i), t0 + make_interval(secs => i), 'legacy_pending'); end loop;
  perform pg_temp.add_row(o6p_7, pg_temp.req_uuid(7), t0 + interval '7 seconds', 'active');
  p_ref := pg_temp.ref_poll(c,inc,dig,o6p_7)::text;
  for k in 1..20 loop
    p_new := atum.host_drain_poll(c,inc,dig,o6p_7)::text;
    if p_new <> p_ref or jsonb_array_length(p_new::jsonb) <> 7 then ok_6p_7 := false; end if;
  end loop;
  perform set_config('t.q6p_7', (ok_6p_7 and pg_temp.cursor_count(o6p_7) = 0)::text, true);
end $$;

select ok(current_setting('t.q0')::boolean, '0 rows: byte-identical to 0463, 0 cursor rows');
select ok(current_setting('t.q1a')::boolean, '1 active row: byte-identical to 0463, 0 cursor rows');
select ok(current_setting('t.q1f')::boolean, '1 failed row: byte-identical to 0463, 0 cursor rows');
select ok(current_setting('t.q6f')::boolean, '6 unchanged failures: all 6 every poll, byte-identical to 0463, 0 cursor rows');
select ok(current_setting('t.q6p')::boolean, '6 legacy pending: all 6 every poll, byte-identical to 0463, 0 cursor rows');
select ok(current_setting('t.q32')::boolean, '32 unchanged failures: all 32 every poll, byte-identical to 0463, 0 cursor rows');
select ok(current_setting('t.q6_7')::boolean, '6 failures + request 7: all 7 remain listed every poll, byte-identical to 0463, 0 cursor rows');
select ok(current_setting('t.q6p_7')::boolean, '6 legacy pending + request 7: all 7 remain listed every poll, byte-identical to 0463, 0 cursor rows');

-- Helper to verify coverage window over N polls: every id in p_must appears on EVERY poll,
-- every id in p_rot appears at least once in any p_window consecutive polls,
-- and every page has p_page_len rows in ascending (created_at, request) order.
create function pg_temp.check_rotation(
  p_owner uuid,
  p_polls int,
  p_page_len int,
  p_must uuid[],
  p_rot uuid[],
  p_window int,
  p_computer uuid default '46340000-0000-4000-8000-000000000001',
  p_incarnation uuid default '46340000-0000-4000-8000-000000000002',
  p_digest text default repeat('a',64)
) returns jsonb language plpgsql as $$
declare
  pages jsonb := '[]';
  ids uuid[];
  ordered uuid[];
  must_ok boolean := true;
  len_ok boolean := true;
  order_ok boolean := true;
  win_ok boolean := true;
  x uuid;
  seen boolean;
begin
  for p in 1..p_polls loop
    ids := pg_temp.poll_ids(p_owner, p_computer, p_incarnation, p_digest);
    if coalesce(array_length(ids, 1), 0) <> p_page_len then len_ok := false; end if;
    select array_agg(d.request order by d.created_at, d.request) into ordered
      from atum_private.owner_drains d where d.owner=p_owner and d.request = any(ids);
    if ids is distinct from ordered then order_ok := false; end if;
    foreach x in array p_must loop
      if not (x = any(ids)) then must_ok := false; end if;
    end loop;
    pages := pages || jsonb_build_array(to_jsonb(ids));
  end loop;
  for start_i in 0..(p_polls - p_window) loop
    foreach x in array p_rot loop
      seen := false;
      for off in 0..(p_window - 1) loop
        if (pages->(start_i + off)) ? x::text then seen := true; exit; end if;
      end loop;
      if not seen then win_ok := false; exit; end if;
    end loop;
    if not win_ok then exit; end if;
  end loop;
  return jsonb_build_object('len_ok',len_ok,'order_ok',order_ok,'must_ok',must_ok,'win_ok',win_ok);
end $$;

-- 3. 32 unchanged failures (and legacy pending) + request 33, plus 3-owed case, isolation, and 0633 combo.
do $$
declare
  o_fail uuid := gen_random_uuid();
  o_leg uuid := gen_random_uuid();
  o_3owed uuid := gen_random_uuid();
  o_iso uuid := gen_random_uuid();
  o_633 uuid := gen_random_uuid();
  t0 timestamptz := '2026-12-13 02:00:00+00';
  c1 uuid := '46340000-0000-4000-8000-000000000001';
  i1 uuid := '46340000-0000-4000-8000-000000000002';
  d1 text := repeat('a',64);
  c2 uuid := '46340000-0000-4000-8000-000000000003';
  i2 uuid := '46340000-0000-4000-8000-000000000004';
  d2 text := repeat('b',64);
  ag1 uuid := '46342000-0000-4000-8000-000000000011';
  ag2 uuid := '46342000-0000-4000-8000-000000000012';
  rot31 uuid[];
  snap_before text; snap_after text;
  r_fail jsonb; r_leg jsonb; r_3owed jsonb;
  ref_has_33 boolean;
  b_before uuid[]; b_after uuid[];
  ack_res jsonb;
begin
  select array_agg(pg_temp.req_uuid(i) order by i) into rot31 from generate_series(1,31) i;

  -- 32 failed + request 33 active
  for i in 1..32 loop perform pg_temp.add_row(o_fail, pg_temp.req_uuid(i), t0 + make_interval(secs => i), 'failed'); end loop;
  perform pg_temp.add_row(o_fail, pg_temp.req_uuid(33), t0 + interval '33 seconds', 'active');
  ref_has_33 := exists(select 1 from jsonb_array_elements(pg_temp.ref_poll(c1,i1,d1,o_fail)) e where e->>'requestId' = pg_temp.req_uuid(33)::text);
  perform set_config('t.ref_starves_33', (not ref_has_33)::text, true);

  select md5(coalesce(string_agg((d.request,d.state,d.resume_requested,h.drain_state,h.resume_state,h.drain_reports,h.resume_reports)::text, '|' order by d.request), ''))
    into snap_before
    from atum_private.owner_drains d join atum_private.owner_drain_hosts h using(owner,request) where d.owner=o_fail;
  r_fail := pg_temp.check_rotation(o_fail, 10, 32, array[pg_temp.req_uuid(32), pg_temp.req_uuid(33)], rot31, 2);
  select md5(coalesce(string_agg((d.request,d.state,d.resume_requested,h.drain_state,h.resume_state,h.drain_reports,h.resume_reports)::text, '|' order by d.request), ''))
    into snap_after
    from atum_private.owner_drains d join atum_private.owner_drain_hosts h using(owner,request) where d.owner=o_fail;
  perform set_config('t.f32_page', ((r_fail->>'len_ok')::boolean and (r_fail->>'order_ok')::boolean and (r_fail->>'must_ok')::boolean)::text, true);
  perform set_config('t.f32_win', (r_fail->>'win_ok')::text, true);
  perform set_config('t.f32_cursor_rows', (pg_temp.cursor_count(o_fail) = 1 and snap_before = snap_after)::text, true);

  -- 32 legacy pending + request 33 active
  for i in 1..32 loop perform pg_temp.add_row(o_leg, pg_temp.req_uuid(i), t0 + make_interval(secs => i), 'legacy_pending'); end loop;
  perform pg_temp.add_row(o_leg, pg_temp.req_uuid(33), t0 + interval '33 seconds', 'active');
  r_leg := pg_temp.check_rotation(o_leg, 10, 32, array[pg_temp.req_uuid(32), pg_temp.req_uuid(33)], rot31, 2);
  perform set_config('t.leg32', ((r_leg->>'len_ok')::boolean and (r_leg->>'order_ok')::boolean and (r_leg->>'must_ok')::boolean and (r_leg->>'win_ok')::boolean)::text, true);

  -- 32 failures + unacked release (33) + active drain (34)
  for i in 1..32 loop perform pg_temp.add_row(o_3owed, pg_temp.req_uuid(i), t0 + make_interval(secs => i), 'failed'); end loop;
  perform pg_temp.add_row(o_3owed, pg_temp.req_uuid(33), t0 + interval '33 seconds', 'unacked_release');
  perform pg_temp.add_row(o_3owed, pg_temp.req_uuid(34), t0 + interval '34 seconds', 'active');
  r_3owed := pg_temp.check_rotation(o_3owed, 10, 32, array[pg_temp.req_uuid(32), pg_temp.req_uuid(33), pg_temp.req_uuid(34)], rot31, 2);
  perform set_config('t.owed3', ((r_3owed->>'len_ok')::boolean and (r_3owed->>'order_ok')::boolean and (r_3owed->>'must_ok')::boolean and (r_3owed->>'win_ok')::boolean)::text, true);

  -- Per-host isolation: same owner on c1 and c2; c1 has 32 failures + 33 active, c2 has 33 unacked releases.
  for i in 1..32 loop
    perform pg_temp.add_row(o_iso, pg_temp.req_uuid(i), t0 + make_interval(secs => i), 'failed', c1, i1);
    insert into atum_private.owner_drain_hosts(owner,request,computer,incarnation,bindings)
      values(o_iso, pg_temp.req_uuid(i), c2, i2, '[]'::jsonb);
  end loop;
  perform pg_temp.add_row(o_iso, pg_temp.req_uuid(33), t0 + interval '33 seconds', 'unacked_release', c1, i1);
  insert into atum_private.owner_drain_hosts(owner,request,computer,incarnation,bindings)
    values(o_iso, pg_temp.req_uuid(33), c2, i2, '[]'::jsonb);
  b_before := pg_temp.poll_ids(o_iso, c2, i2, d2);
  perform atum.host_drain_poll(c1, i1, d1, o_iso);
  perform atum.host_drain_poll(c1, i1, d1, o_iso);
  b_after := pg_temp.poll_ids(o_iso, c2, i2, d2);
  perform set_config('t.iso', (
    b_before = b_after
    and not (pg_temp.req_uuid(33) = any(b_after))
    and (select count(*) from atum_private.owner_drain_cursors where owner=o_iso and computer=c2) = 0
    and (select count(*) from atum_private.owner_drain_cursors where owner=o_iso and computer=c1) = 1
  )::text, true);

  -- Combined 0633 + 0634: 32 rotating failures + request 33 with 2 agents where failed survives late pending.
  for i in 1..32 loop perform pg_temp.add_row(o_633, pg_temp.req_uuid(i), t0 + make_interval(secs => i), 'failed'); end loop;
  perform atum.host_drain_request(o_633, pg_temp.req_uuid(33), jsonb_build_array(jsonb_build_object(
    'owner',o_633,'computer',c1,'incarnation',i1,'bindings',jsonb_build_array(
      jsonb_build_object('owner',o_633,'agent',ag1,'computer',c1,'incarnation',i1,'generation',1,'desired','running'),
      jsonb_build_object('owner',o_633,'agent',ag2,'computer',c1,'incarnation',i1,'generation',1,'desired','running')
    ))), 300);
  perform atum.host_drain_status(o_633, pg_temp.req_uuid(33), 'resume');
  perform atum.host_drain_ack(c1, i1, d1, o_633, pg_temp.req_uuid(33), 'resume', jsonb_build_array(
    jsonb_build_object('agent',ag1,'generation',1,'state','failed'),
    jsonb_build_object('agent',ag2,'generation',1,'state','failed')
  ), 'failed');
  perform atum.host_drain_ack(c1, i1, d1, o_633, pg_temp.req_uuid(33), 'resume', jsonb_build_array(
    jsonb_build_object('agent',ag1,'generation',1,'state','resumed'),
    jsonb_build_object('agent',ag2,'generation',1,'state','pending')
  ), 'pending');
  ack_res := atum.host_drain_status(o_633, pg_temp.req_uuid(33))->'hosts'->0;
  perform set_config('t.combo633', (
    ack_res->>'resume_state' = 'failed'
    and ack_res->'resume_reports'->(ag1::text)->>'state' = 'resumed'
    and ack_res->'resume_reports'->(ag2::text)->>'state' = 'failed'
    and pg_temp.req_uuid(33) = any(pg_temp.poll_ids(o_633))
  )::text, true);
end $$;

select ok(current_setting('t.ref_starves_33')::boolean, '0463 reference hides request 33 behind 32 failures (non-vacuous)');
select ok(current_setting('t.f32_page')::boolean, '32 failures + request 33: request 33 and marker 32 on every page, 32 rows ordered');
select ok(current_setting('t.f32_win')::boolean, '32 failures + request 33: every older receipt surfaces within 2 consecutive polls');
select ok(current_setting('t.f32_cursor_rows')::boolean, '32 failures + request 33: exactly 1 cursor row written and zero drain rows mutated');
select ok(current_setting('t.leg32')::boolean, '32 legacy pending + request 33: request 33 every poll, all older receipts within 2 polls');
select ok(current_setting('t.owed3')::boolean, '32 failures + unacked release + active drain: all 3 owed rows every poll, 31 older within 2 polls');
select ok(current_setting('t.iso')::boolean, 'marker and cursor are isolated per host queue for the same owner');
select ok(current_setting('t.combo633')::boolean, '0633 ack merge and 0634 poll rotation compose cleanly on request 33');

-- 4. Astra R3 tuple-marker fix: 32 failures sharing the EXACT same microsecond created_at + request 33.
do $$
declare
  o_tie32 uuid := gen_random_uuid();
  o_tie_act uuid := gen_random_uuid();
  o_tie_rel uuid := gen_random_uuid();
  o_tie_same uuid := gen_random_uuid();
  t_same timestamptz := '2026-12-13 03:00:00.123456+00';
  rot31 uuid[];
  r1 jsonb; r2 jsonb; r3 jsonb;
begin
  select array_agg(pg_temp.req_uuid(i) order by i) into rot31 from generate_series(1,31) i;

  -- 32 tied failures alone -> all 32 listed, 0 cursor rows.
  for i in 1..32 loop perform pg_temp.add_row(o_tie32, pg_temp.req_uuid(i), t_same, 'failed'); end loop;
  perform set_config('t.tie32', (
    array_length(pg_temp.poll_ids(o_tie32), 1) = 32 and pg_temp.cursor_count(o_tie32) = 0
  )::text, true);

  -- 32 tied failures at t_same + active request 33 at t_same + 1us.
  for i in 1..32 loop perform pg_temp.add_row(o_tie_act, pg_temp.req_uuid(i), t_same, 'failed'); end loop;
  perform pg_temp.add_row(o_tie_act, pg_temp.req_uuid(33), t_same + interval '1 microsecond', 'active');
  r1 := pg_temp.check_rotation(o_tie_act, 10, 32, array[pg_temp.req_uuid(32), pg_temp.req_uuid(33)], rot31, 2);
  perform set_config('t.tie_act', ((r1->>'len_ok')::boolean and (r1->>'order_ok')::boolean and (r1->>'must_ok')::boolean and (r1->>'win_ok')::boolean)::text, true);

  -- 32 tied failures at t_same + unacked released request 33 at t_same + 1us.
  for i in 1..32 loop perform pg_temp.add_row(o_tie_rel, pg_temp.req_uuid(i), t_same, 'failed'); end loop;
  perform pg_temp.add_row(o_tie_rel, pg_temp.req_uuid(33), t_same + interval '1 microsecond', 'unacked_release');
  r2 := pg_temp.check_rotation(o_tie_rel, 10, 32, array[pg_temp.req_uuid(32), pg_temp.req_uuid(33)], rot31, 2);
  perform set_config('t.tie_rel', ((r2->>'len_ok')::boolean and (r2->>'order_ok')::boolean and (r2->>'must_ok')::boolean and (r2->>'win_ok')::boolean)::text, true);

  -- 32 tied failures at t_same + unacked released request 33 ALSO at t_same with larger UUID (req_uuid(33) > req_uuid(32)).
  for i in 1..32 loop perform pg_temp.add_row(o_tie_same, pg_temp.req_uuid(i), t_same, 'failed'); end loop;
  perform pg_temp.add_row(o_tie_same, pg_temp.req_uuid(33), t_same, 'unacked_release');
  r3 := pg_temp.check_rotation(o_tie_same, 10, 32, array[pg_temp.req_uuid(32), pg_temp.req_uuid(33)], rot31, 2);
  perform set_config('t.tie_same', ((r3->>'len_ok')::boolean and (r3->>'order_ok')::boolean and (r3->>'must_ok')::boolean and (r3->>'win_ok')::boolean)::text, true);
end $$;

select ok(current_setting('t.tie32')::boolean, 'tuple marker: 32 equal-microsecond failures alone return all 32 with 0 cursor rows');
select ok(current_setting('t.tie_act')::boolean, 'tuple marker: 32 equal-microsecond failures + active request 33 never starves request 33, older rotate in 2 polls');
select ok(current_setting('t.tie_rel')::boolean, 'tuple marker: 32 equal-microsecond failures + released request 33 (+1us) never starves request 33, older rotate in 2 polls');
select ok(current_setting('t.tie_same')::boolean, 'tuple marker: 32 equal-microsecond failures + released request 33 (same microsecond, larger UUID) never starves request 33');

-- 5. Worst-case 4-slot rotation (K=11 in 3 polls, K=99 in 25 polls = ceil(K/4)) + P2 active-drain visibility.
do $$
declare
  o_k11 uuid := gen_random_uuid();
  o_k99 uuid := gen_random_uuid();
  t0 timestamptz := '2026-12-13 04:00:00+00';
  rot11 uuid[]; owed28_a uuid[];
  rot99 uuid[]; owed28_b uuid[];
  rk11 jsonb; rk99 jsonb;
  p2_absent_at_28 boolean; p2_present_at_27 boolean;
  ids uuid[];
begin
  -- K=11: 12 failures (r1..r12, marker r12 -> 11 older r1..r11) + 30 unacked releases (r13..r42) + 1 active drain (r43).
  -- Owed = r12..r43 (32 rows); first 28 owed = r12..r39. Active drain r43 has 31 owed ahead.
  for i in 1..12 loop perform pg_temp.add_row(o_k11, pg_temp.req_uuid(i), t0 + make_interval(secs => i), 'failed'); end loop;
  for i in 13..42 loop perform pg_temp.add_row(o_k11, pg_temp.req_uuid(i), t0 + make_interval(secs => i), 'unacked_release'); end loop;
  perform pg_temp.add_row(o_k11, pg_temp.req_uuid(43), t0 + interval '43 seconds', 'active');
  select array_agg(pg_temp.req_uuid(i) order by i) into rot11 from generate_series(1,11) i;
  select array_agg(pg_temp.req_uuid(i) order by i) into owed28_a from generate_series(12,39) i;
  rk11 := pg_temp.check_rotation(o_k11, 12, 32, owed28_a, rot11, 3);
  perform set_config('t.k11', ((rk11->>'len_ok')::boolean and (rk11->>'order_ok')::boolean and (rk11->>'must_ok')::boolean and (rk11->>'win_ok')::boolean)::text, true);

  -- P2 wording check: resolve r13..r14 (marker moves to r14, r12 moves to older -> 28 owed r15..r42 precede r43 -> absent);
  -- resolve r15 (27 owed r16..r42 precede r43 -> listed).
  update atum_private.owner_drain_hosts set resume_state='resumed' where owner=o_k11 and request in (pg_temp.req_uuid(13), pg_temp.req_uuid(14));
  ids := pg_temp.poll_ids(o_k11);
  p2_absent_at_28 := not (pg_temp.req_uuid(43) = any(ids));
  update atum_private.owner_drain_hosts set resume_state='resumed' where owner=o_k11 and request = pg_temp.req_uuid(15);
  ids := pg_temp.poll_ids(o_k11);
  p2_present_at_27 := (pg_temp.req_uuid(43) = any(ids));
  perform set_config('t.p2', (p2_absent_at_28 and p2_present_at_27)::text, true);

  -- K=99: 100 failures (r1..r100, marker r100 -> 99 older r1..r99) + 40 unacked releases (r101..r140) + 1 active drain (r141).
  -- Owed = r100..r141 (42 rows); first 28 owed = r100..r127.
  for i in 1..100 loop perform pg_temp.add_row(o_k99, pg_temp.req_uuid(i), t0 + make_interval(secs => i), 'failed'); end loop;
  for i in 101..140 loop perform pg_temp.add_row(o_k99, pg_temp.req_uuid(i), t0 + make_interval(secs => i), 'unacked_release'); end loop;
  perform pg_temp.add_row(o_k99, pg_temp.req_uuid(141), t0 + interval '141 seconds', 'active');
  select array_agg(pg_temp.req_uuid(i) order by i) into rot99 from generate_series(1,99) i;
  select array_agg(pg_temp.req_uuid(i) order by i) into owed28_b from generate_series(100,127) i;
  rk99 := pg_temp.check_rotation(o_k99, 50, 32, owed28_b, rot99, 25);
  perform set_config('t.k99', ((rk99->>'len_ok')::boolean and (rk99->>'order_ok')::boolean and (rk99->>'must_ok')::boolean and (rk99->>'win_ok')::boolean)::text, true);
end $$;

select ok(current_setting('t.k11')::boolean, 'worst-case 4 slots (K=11): first 28 owed every poll, all 11 older within 3 polls (ceil(11/4))');
select ok(current_setting('t.p2')::boolean, 'P2 active drain: absent when 28 owed precede it, listed when 27 owed precede it');
select ok(current_setting('t.k99')::boolean, 'worst-case 4 slots (K=99): first 28 owed every poll, all 99 older within 25 polls (ceil(99/4))');

-- 5b. S10 account-deletion / 0573:1122-1123 drain-receipt erasure removes owner_drain_cursors rows.
do $$
declare
  o_erase uuid := gen_random_uuid();
  o_keep uuid := gen_random_uuid();
  t0 timestamptz := '2026-12-13 04:30:00+00';
  c1 uuid := '46340000-0000-4000-8000-000000000001';
  i1 uuid := '46340000-0000-4000-8000-000000000002';
  d1 text := repeat('a',64);
  had_both boolean;
  erase_after int;
  keep_after int;
begin
  for i in 1..33 loop
    perform pg_temp.add_row(o_erase, pg_temp.req_uuid(i), t0 + make_interval(secs => i), 'failed', c1, i1);
    perform pg_temp.add_row(o_keep, pg_temp.req_uuid(i), t0 + make_interval(secs => i), 'failed', c1, i1);
  end loop;
  -- Poll both owners so each writes an owner_drain_cursors row (33 failed => 32 older rotating over 31 slots).
  perform atum.host_drain_poll(c1, i1, d1, o_erase);
  perform atum.host_drain_poll(c1, i1, d1, o_keep);
  had_both := (pg_temp.cursor_count(o_erase) = 1 and pg_temp.cursor_count(o_keep) = 1);
  -- Execute exact 0573_account_deletion_erasure.sql:1122-1123 deletes for o_erase.
  delete from atum_private.owner_drain_hosts where owner = o_erase;
  delete from atum_private.owner_drains where owner = o_erase;
  erase_after := pg_temp.cursor_count(o_erase);
  keep_after := pg_temp.cursor_count(o_keep);
  perform set_config('t.s10_erase', (had_both and erase_after = 0 and keep_after = 1)::text, true);
end $$;
select ok(current_setting('t.s10_erase')::boolean,
  'S10 erasure (0573:1122-1123) cascades and removes erased owner cursors while keeping unrelated owners intact');

-- 6. Guarded rollback refusal & clean restoration.
-- Re-enroll earlier fixture computers so their old incarnations are dead (testing dead-incarnation exclusion too).
select from atum.agent_runtime_host_register('46340000-0000-4000-8000-000000000001','46340000-0000-4000-8000-000000000091',repeat('a',64));
select from atum.agent_runtime_host_register('46340000-0000-4000-8000-000000000003','46340000-0000-4000-8000-000000000093',repeat('b',64));
select from atum.agent_runtime_host_register('46340000-0000-4000-8000-000000000010','46340000-0000-4000-8000-000000000011',repeat('c',64));

-- Exact rollback guard logic from supabase/rollbacks/0634_owner_drain_poll_rotation.down.sql.
create function pg_temp.rb_guard() returns boolean language plpgsql as $$
declare v_md5 text; v_requests bigint; v_queues bigint;
begin
  select md5(prosrc) into v_md5 from pg_catalog.pg_proc
  where oid = to_regprocedure('atum.host_drain_poll(uuid,uuid,text,uuid)');
  if v_md5 is null or v_md5 not in ('2f61826f8bbbd7512829f2241778784e','5b26f9a9b9f309967b3f51efade16865') then
    raise exception '0634 rollback refused: atum.host_drain_poll is not the 0634 body (md5 %)', v_md5;
  end if;
  lock table atum_private.agent_runtime_hosts in share mode;
  lock table atum_private.owner_drains in access exclusive mode;
  if to_regclass('atum_private.owner_drain_cursors') is not null then
    lock table atum_private.owner_drain_cursors in access exclusive mode;
  end if;
  select count(*),count(distinct (q.owner,q.computer,q.incarnation)) into v_requests,v_queues
  from (select h.owner,h.computer,h.incarnation,d.resume_requested,h.resume_state,h.resume_reports,
          count(*) over (partition by h.owner,h.computer,h.incarnation order by d.created_at) as place
        from atum_private.owner_drain_hosts h join atum_private.owner_drains d using(owner,request)
        where not d.resume_requested or h.resume_state<>'resumed') q
  join atum_private.agent_runtime_hosts e on e.computer=q.computer and e.incarnation=q.incarnation
  where q.place>32 and (not q.resume_requested or (q.resume_state='pending' and q.resume_reports='{}'));
  if v_requests>0 then
    raise exception '0634 rollback refused: % request(s) on % enrolled host queue(s) would leave the 0463 page before the host has seen their release', v_requests, v_queues;
  end if;
  return true;
end $$;

-- With only dead incarnations holding >32 rows, rollback guard passes.
select ok(pg_temp.rb_guard(), 'rollback guard ignores dead incarnations from earlier fixtures');

-- Seed enrolled host ...0010 with 32 failures + active request 33.
do $$
declare
  o_rb uuid := '46349000-0000-4000-8000-000000000001';
  t0 timestamptz := '2026-12-13 05:00:00+00';
begin
  for i in 1..32 loop
    perform pg_temp.add_row(o_rb, pg_temp.req_uuid(i), t0 + make_interval(secs => i), 'failed',
      '46340000-0000-4000-8000-000000000010','46340000-0000-4000-8000-000000000011');
  end loop;
  perform pg_temp.add_row(o_rb, pg_temp.req_uuid(33), t0 + interval '33 seconds', 'active',
    '46340000-0000-4000-8000-000000000010','46340000-0000-4000-8000-000000000011');
  -- Poll once so a cursor row exists before rollback refusal.
  perform atum.host_drain_poll('46340000-0000-4000-8000-000000000010','46340000-0000-4000-8000-000000000011',repeat('c',64),o_rb);
end $$;

select throws_ok(
  $$select pg_temp.rb_guard()$$,
  'P0001',
  '0634 rollback refused: 1 request(s) on 1 enrolled host queue(s) would leave the 0463 page before the host has seen their release',
  'rollback refused while active request 33 sits behind 32 failures on an enrolled host');

-- Release request 33 without any resume report: still refused.
select from atum.host_drain_status('46349000-0000-4000-8000-000000000001', pg_temp.req_uuid(33), 'resume');
select throws_ok(
  $$select pg_temp.rb_guard()$$,
  'P0001',
  '0634 rollback refused: 1 request(s) on 1 enrolled host queue(s) would leave the 0463 page before the host has seen their release',
  'rollback still refused after release while resume_state=pending and resume_reports={}');

-- Complete release on request 33: guard now allows rollback.
select from atum.host_drain_ack(
  '46340000-0000-4000-8000-000000000010','46340000-0000-4000-8000-000000000011',repeat('c',64),
  '46349000-0000-4000-8000-000000000001', pg_temp.req_uuid(33), 'resume',
  jsonb_build_array(jsonb_build_object('agent','46342000-0000-4000-8000-000000000001','generation',1,'state','resumed')),
  'resumed');
select ok(pg_temp.rb_guard(), 'rollback guard passes once request 33 release completes');

-- Timestamp-tie safety in rollback guard: 32 failures + unseen released request 33 sharing exact timestamp T.
do $$
declare
  o_rbt uuid := '46349000-0000-4000-8000-000000000002';
  t_same timestamptz := '2026-12-13 06:00:00.654321+00';
begin
  for i in 1..32 loop
    perform pg_temp.add_row(o_rbt, pg_temp.req_uuid(i), t_same, 'failed',
      '46340000-0000-4000-8000-000000000010','46340000-0000-4000-8000-000000000011');
  end loop;
  perform pg_temp.add_row(o_rbt, pg_temp.req_uuid(33), t_same, 'unacked_release',
    '46340000-0000-4000-8000-000000000010','46340000-0000-4000-8000-000000000011');
end $$;
select throws_ok(
  $$select pg_temp.rb_guard()$$,
  'P0001',
  '0634 rollback refused: 1 request(s) on 1 enrolled host queue(s) would leave the 0463 page before the host has seen their release',
  'rollback guard conservatively refuses timestamp-tied unseen release at place 33');

-- Complete the tied release, then run the exact rollback restore + table drop inside this test transaction.
select from atum.host_drain_ack(
  '46340000-0000-4000-8000-000000000010','46340000-0000-4000-8000-000000000011',repeat('c',64),
  '46349000-0000-4000-8000-000000000002', pg_temp.req_uuid(33), 'resume',
  jsonb_build_array(jsonb_build_object('agent','46342000-0000-4000-8000-000000000001','generation',1,'state','resumed')),
  'resumed');
select pg_temp.rb_guard();
create or replace function atum.host_drain_poll(p_computer uuid,p_incarnation uuid,p_digest text,p_owner uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r record; result jsonb:='[]'; status jsonb;
begin
 perform atum.agent_runtime_host_snapshot(p_computer,p_incarnation,p_digest);
 for r in select d.request,h.bindings from atum_private.owner_drains d join atum_private.owner_drain_hosts h using(owner,request)
 where d.owner=p_owner and h.computer=p_computer and h.incarnation=p_incarnation
 and (not d.resume_requested or h.resume_state<>'resumed') order by d.created_at limit 32 loop
  status:=atum.host_drain_status(p_owner,r.request);
  result:=result||jsonb_build_array(jsonb_build_object('owner',p_owner,'requestId',r.request,
    'state',status->'state','resume_requested',status->'resume_requested','deadline_at',status->'deadline_at',
    'computer',p_computer,'incarnation',p_incarnation,'bindings',r.bindings));
 end loop;
 return result;
end $$;
revoke all on function atum.host_drain_poll(uuid,uuid,text,uuid) from public,anon,authenticated;
grant execute on function atum.host_drain_poll(uuid,uuid,text,uuid) to service_role;
drop table if exists atum_private.owner_drain_cursors;

select is((select md5(prosrc) from pg_proc where oid='atum.host_drain_poll(uuid,uuid,text,uuid)'::regprocedure),
  '5b26f9a9b9f309967b3f51efade16865', 'clean rollback restores exact 0463 host_drain_poll body');
select is(to_regclass('atum_private.owner_drain_cursors'), null, 'clean rollback drops atum_private.owner_drain_cursors');
select ok(
  has_function_privilege('service_role','atum.host_drain_poll(uuid,uuid,text,uuid)','EXECUTE')
  and not has_function_privilege('anon','atum.host_drain_poll(uuid,uuid,text,uuid)','EXECUTE')
  and not has_function_privilege('authenticated','atum.host_drain_poll(uuid,uuid,text,uuid)','EXECUTE')
  and not exists(select 1 from pg_proc p, aclexplode(p.proacl) x
    where p.oid='atum.host_drain_poll(uuid,uuid,text,uuid)'::regprocedure and x.grantee=0)
  and (select md5(prosrc) from pg_proc where oid='atum.host_drain_ack(uuid,uuid,text,uuid,uuid,text,jsonb,text)'::regprocedure)='f535014b30eae42c46bf89ed3f05bddf',
  'clean rollback preserves poll grants and leaves 0633 host_drain_ack untouched');

select * from finish();
rollback;
