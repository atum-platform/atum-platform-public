begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

create function pg_temp.agent_create_begin(p_owner uuid,p_request uuid,p_name text) returns jsonb
language plpgsql as $$ declare r jsonb; begin
  if to_regprocedure('atum.matrix_agent_create_begin(uuid,uuid,text,boolean)') is null then
    return atum.matrix_agent_create_begin(p_owner,p_request,p_name);
  end if;
  execute 'select atum.matrix_agent_create_begin($1,$2,$3,true)' into r using p_owner,p_request,p_name;
  return r;
end $$;

-- LA10 / Contract 5 (spec/canonical-room/v1): one canonical room per app and per
-- agent for a given owner, read back as `room_id` in atum.app_bot_status and
-- `roomId` on every active top-level row of atum.matrix_agents_projection. The
-- fixtures here are the pack's acceptance oracle: explicit null is legal, a
-- missing field is not, and nothing but a room ID crosses the boundary.

-- ── The authority is private, service-only, and exact ─────────────────────────
select ok((select relrowsecurity from pg_class where oid='atum_private.canonical_rooms'::regclass),
  'the canonical mapping table has row level security');
select ok(not has_table_privilege(r,'atum_private.canonical_rooms','SELECT,INSERT,UPDATE,DELETE'),
  r||' has no direct canonical mapping access') from unnest(array['public','anon','authenticated','service_role','ledger_service','atum_drive_ingress']) r;
select ok(has_function_privilege('service_role','atum_private.canonical_room_record(uuid,uuid,uuid,text)','EXECUTE')
  and not has_function_privilege('anon','atum_private.canonical_room_record(uuid,uuid,uuid,text)','EXECUTE')
  and not has_function_privilege('authenticated','atum_private.canonical_room_record(uuid,uuid,uuid,text)','EXECUTE')
  and not has_function_privilege('public','atum_private.canonical_room_record(uuid,uuid,uuid,text)','EXECUTE'),
  'recording is an internal service-only mechanism');
select ok(has_function_privilege('service_role','atum.app_bot_status(uuid,text)','EXECUTE')
  and not has_function_privilege('anon','atum.app_bot_status(uuid,text)','EXECUTE')
  and not has_function_privilege('authenticated','atum.app_bot_status(uuid,text)','EXECUTE')
  and has_function_privilege('service_role','atum.matrix_agents_projection(uuid)','EXECUTE')
  and not has_function_privilege('anon','atum.matrix_agents_projection(uuid)','EXECUTE')
  and not has_function_privilege('authenticated','atum.matrix_agents_projection(uuid)','EXECUTE'),
  'the two owner reads stay service-only');
select ok((select bool_and(prosecdef and proconfig='{"search_path=pg_catalog, pg_temp"}') from pg_proc
  where oid='atum_private.canonical_room_record(uuid,uuid,uuid,text)'::regprocedure),
  'the record mechanism keeps its definer and search path');
select ok((select bool_and(prosecdef and proconfig='{"search_path=pg_catalog, pg_temp"}') from pg_proc
  where oid in ('atum.app_bot_status(uuid,text)'::regprocedure,'atum.matrix_agents_projection(uuid)'::regprocedure)),
  'both owner reads keep their definer and search path');

-- ── Fixture: one owner, a default agent, a created agent, a tombstone ─────────
select set_config('cr.owner',(atum.matrix_resolve_principal('https://canonical.example','CR-OWNER')->>'principal'),true);
select set_config('cr.other',(atum.matrix_resolve_principal('https://canonical.example','CR-OTHER')->>'principal'),true);
select set_config('cr.agent',atum.matrix_assign_agent(current_setting('cr.owner')::uuid,
  'https://canonical.example','cr-default','@cr-default:canonical.example')::text,true);
select set_config('cr.other_agent',atum.matrix_assign_agent(current_setting('cr.other')::uuid,
  'https://canonical.example','cr-other','@cr-other:canonical.example')::text,true);
create temporary table cr_alfred_begin on commit drop as
  select atum.matrix_agent_create_begin(current_setting('cr.owner')::uuid,'24400000-0000-4000-8000-000000000031','Alfred') r;
create temporary table cr_alfred on commit drop as
  select atum.matrix_agent_create_finish(current_setting('cr.owner')::uuid,'24400000-0000-4000-8000-000000000031',
    'https://canonical.example','cr-alfred','@'||(select r->>'username' from cr_alfred_begin)||':canonical.example') r;
select set_config('cr.alfred',(select r->'agent'->>'principal' from cr_alfred),true);
select ledger.topup(current_setting('cr.owner')::uuid, 60000000000, '0244-hire', '0244:hire:owner');
create temporary table cr_baba_begin on commit drop as
  select pg_temp.agent_create_begin(current_setting('cr.owner')::uuid,'24400000-0000-4000-8000-000000000032','Bà Ba') r;
create temporary table cr_baba on commit drop as
  select atum.matrix_agent_create_finish(current_setting('cr.owner')::uuid,'24400000-0000-4000-8000-000000000032',
    'https://canonical.example','cr-baba','@'||(select r->>'username' from cr_baba_begin)||':canonical.example') r;
select set_config('cr.baba',(select r->'agent'->>'principal' from cr_baba),true);
select set_config('cr.baba_assistant',(select r->'agent'->>'id' from cr_baba),true);

-- ── app-bot status: explicit null before any mapping (fixture app-bot-status-null) ──
select ok(atum.app_bot_status(current_setting('cr.owner')::uuid,'moon') ? 'room_id',
  'the status envelope always carries room_id');
select is(atum.app_bot_status(current_setting('cr.owner')::uuid,'moon')->'room_id','null'::jsonb,
  'no recorded mapping reads as explicit null, never a missing field');
select is(atum.app_bot_status(current_setting('cr.owner')::uuid,'moon')->>'profile','atum.app-bot-status/1',
  'the established profile envelope is unchanged');

-- ── Recording refuses anything but exact shape (fixtures *-malformed/short/oversized) ──
select throws_ok($$select atum_private.canonical_room_record(current_setting('cr.owner')::uuid,
  '00000000-0000-4000-8000-000000000002',null,'room:atum.example')$$,'22023','canonical_room_invalid',
  'a room without a leading ! is refused');
select throws_ok($$select atum_private.canonical_room_record(current_setting('cr.owner')::uuid,
  '00000000-0000-4000-8000-000000000002',null,'!ab')$$,'22023','canonical_room_invalid',
  'a room under four bytes is refused');
select throws_ok($$select atum_private.canonical_room_record(current_setting('cr.owner')::uuid,
  '00000000-0000-4000-8000-000000000002',null,'!'||repeat('a',1022)||':b')$$,'22023','canonical_room_invalid',
  'a room over 1024 bytes is refused');
select throws_ok($$select atum_private.canonical_room_record(current_setting('cr.owner')::uuid,
  '00000000-0000-4000-8000-000000000002',null,'!é:ö')$$,'22023','canonical_room_invalid',
  'non-ASCII bytes are refused');
select throws_ok($$select atum_private.canonical_room_record(current_setting('cr.owner')::uuid,
  null,null,'!one:two')$$,'22023','canonical_room_invalid','exactly one key is required (neither given)');
select throws_ok($$select atum_private.canonical_room_record(current_setting('cr.owner')::uuid,
  '00000000-0000-4000-8000-000000000002',current_setting('cr.agent')::uuid,'!one:two')$$,'22023','canonical_room_invalid',
  'exactly one key is required (both given)');
select throws_ok($$select atum_private.canonical_room_record(current_setting('cr.owner')::uuid,
  '00000000-0000-4000-8000-00000000000f',null,'!moonCanonicalRoom:atum.example')$$,'22023','app_bot_unknown',
  'an unknown app is refused');
select throws_ok($$select atum_private.canonical_room_record(current_setting('cr.owner')::uuid,
  null,current_setting('cr.other_agent')::uuid,'!otherRoom:atum.example')$$,'42501','matrix_denied',
  'another owner''s agent is refused');
select throws_ok($$select atum_private.canonical_room_record('24400000-0000-4000-8000-0000000000ff',
  '00000000-0000-4000-8000-000000000002',null,'!moonCanonicalRoom:atum.example')$$,'42501','matrix_denied',
  'an owner with no active human principal is refused');
select is((select count(*)::integer from atum_private.canonical_rooms),0,'no refused call recorded a row');

-- ── The shortest and longest legal rooms are accepted through the mechanism ───
select ok(atum_private.canonical_room_record(current_setting('cr.owner')::uuid,
  '00000000-0000-4000-8000-000000000002',null,'!a:b'),'a four-byte server-qualified room records');
select is(atum.app_bot_status(current_setting('cr.owner')::uuid,'moon')->>'room_id','!a:b',
  'the recorded room reads back exactly');
select ok(atum_private.canonical_room_record(current_setting('cr.owner')::uuid,
  '00000000-0000-4000-8000-000000000002',null,'!'||repeat('a',1021)||':b'),
  'a 1024-byte room records (the exact upper bound)');
select ok(atum_private.canonical_room_record(current_setting('cr.owner')::uuid,
  '00000000-0000-4000-8000-000000000002',null,'!moonCanonicalRoom:atum.example'),
  'a re-record replaces the room for the same key');
select is((select count(*)::integer from atum_private.canonical_rooms where owner=current_setting('cr.owner')::uuid
  and app_id='00000000-0000-4000-8000-000000000002'),1,'one row per owner and app');
select is(atum.app_bot_status(current_setting('cr.owner')::uuid,'moon')->>'room_id','!moonCanonicalRoom:atum.example',
  'the mapped room reads back (fixture app-bot-status-mapped)');
select is(atum.app_bot_status(current_setting('cr.owner')::uuid,'andy')->'room_id','null'::jsonb,
  'a second app keeps its own explicit null');
select is(atum.app_bot_status(current_setting('cr.other')::uuid,'moon')->'room_id','null'::jsonb,
  'a mapping is private to its owner');

-- Direct writes still cannot create a second row for the same key.
select throws_ok($$insert into atum_private.canonical_rooms(owner,app_id,room_id)
  values(current_setting('cr.owner')::uuid,'00000000-0000-4000-8000-000000000002','!second:atum.example')$$,
  '23505',null,'the unique authority refuses a duplicate app mapping');
select throws_ok($$select atum_private.canonical_room_record(current_setting('cr.owner')::uuid,
  '00000000-0000-4000-8000-000000000002',null,'!moonCanonicalRoom:atum.example','extra')$$,
  '42883',null,'the record mechanism takes exactly four arguments');

-- ── Agents: roomId on every active top-level row, never on tombstones ─────────
select ok(exists(select 1 from jsonb_array_elements(
    atum.matrix_agents_projection(current_setting('cr.owner')::uuid)) r
  where r->>'agentPrincipal'=current_setting('cr.agent') and r ? 'roomId' and r->'roomId'='null'::jsonb),
  'an unmapped agent reads as explicit null');
select ok(exists(select 1 from jsonb_array_elements(
    atum.matrix_agents_projection(current_setting('cr.owner')::uuid)) r
  where r->>'agentPrincipal'=current_setting('cr.alfred') and r ? 'roomId' and r->'roomId'='null'::jsonb),
  'every active top-level row carries roomId, even when null');
select ok(not exists(select 1 from jsonb_array_elements(
    atum.matrix_agents_projection(current_setting('cr.owner')::uuid)) r where not (r ? 'roomId')),
  'no active row omits roomId (missing is incompatible, not null)');

select ok(atum_private.canonical_room_record(current_setting('cr.owner')::uuid,
  null,current_setting('cr.agent')::uuid,'!agentCanonicalRoom:atum.example'),'an agent mapping records');
select is((select r->>'roomId' from jsonb_array_elements(
    atum.matrix_agents_projection(current_setting('cr.owner')::uuid)) r
  where r->>'agentPrincipal'=current_setting('cr.agent')),'!agentCanonicalRoom:atum.example',
  'roomId maps to agentPrincipal (fixture agents-list-mixed, mapped row)');
select is((select r->>'roomId' from jsonb_array_elements(
    atum.matrix_agents_projection(current_setting('cr.owner')::uuid)) r
  where r->>'agentPrincipal'=current_setting('cr.alfred')),null::text,
  'the unmapped sibling row stays explicit null (fixture agents-list-mixed, null row)');
select ok((select bool_and(r->>'principal'=r->>'agentPrincipal') from jsonb_array_elements(
    atum.matrix_agents_projection(current_setting('cr.owner')::uuid)) r),
  'the legacy principal key keeps equalling agentPrincipal when present');

-- A retired agent is a tombstone: it never gains roomId and is never an active row,
-- even after a mapping is recorded for its physical principal.
select ok(atum_private.canonical_room_record(current_setting('cr.owner')::uuid,
  null,current_setting('cr.baba')::uuid,'!babaRoom:atum.example'),'a mapping can exist for a retired physical agent');
select atum.matrix_agent_retire(current_setting('cr.owner')::uuid,current_setting('cr.baba_assistant')::uuid);
select ok(exists(select 1 from jsonb_array_elements(
    atum.matrix_agents_projection(current_setting('cr.owner')::uuid)) active_row,
    jsonb_array_elements(active_row->'retired_agents') tombstone
  where tombstone->>'principal'=current_setting('cr.baba')),
  'the retired agent appears as a tombstone on the default row');
select ok(not exists(select 1 from jsonb_array_elements(
    atum.matrix_agents_projection(current_setting('cr.owner')::uuid)) active_row,
    jsonb_array_elements(active_row->'retired_agents') tombstone where tombstone ? 'roomId'),
  'no nested tombstone ever carries roomId (fixture agents-list-default-with-retired)');
select ok(not exists(select 1 from jsonb_array_elements(
    atum.matrix_agents_projection(current_setting('cr.owner')::uuid)) active_row
  where active_row->>'agentPrincipal'=current_setting('cr.baba')),
  'the retired agent is not an active top-level row');
select is(jsonb_array_length(atum.matrix_agents_projection(current_setting('cr.owner')::uuid)),2,
  'the roster keeps only the two active agents');

-- ── A fresh owner is the empty fixture ────────────────────────────────────────
select set_config('cr.fresh',(atum.matrix_resolve_principal('https://canonical.example','CR-FRESH')->>'principal'),true);
select is(atum.matrix_agents_projection(current_setting('cr.fresh')::uuid),'[]'::jsonb,
  'an owner with no agents reads an empty list (fixture agents-list-empty)');

-- ── The reads work as the service role, and only as the service role ──────────
set local role service_role;
select is(atum.app_bot_status(current_setting('cr.owner')::uuid,'moon')->>'room_id','!moonCanonicalRoom:atum.example',
  'service_role reads the mapped app room');
select is((select r->>'roomId' from jsonb_array_elements(
    atum.matrix_agents_projection(current_setting('cr.owner')::uuid)) r
  where r->>'agentPrincipal'=current_setting('cr.agent')),'!agentCanonicalRoom:atum.example',
  'service_role reads the mapped agent room');
select ok(atum_private.canonical_room_record(current_setting('cr.owner')::uuid,
  null,current_setting('cr.alfred')::uuid,'!alfredRoom:atum.example'),'service_role records a mapping');
reset role;
set local role anon;
select throws_ok($$select atum.app_bot_status(current_setting('cr.owner')::uuid,'moon')$$,
  '42501','permission denied for function app_bot_status','anon cannot read the app status');
select throws_ok($$select atum.matrix_agents_projection(current_setting('cr.owner')::uuid)$$,
  '42501','permission denied for function matrix_agents_projection','anon cannot read the roster');
select throws_ok($$select atum_private.canonical_room_record(current_setting('cr.owner')::uuid,
  null,current_setting('cr.agent')::uuid,'!anon:atum.example')$$,
  '42501','permission denied for schema atum_private','anon cannot record a mapping');
reset role;
set local role authenticated;
select throws_ok($$select atum.app_bot_status(current_setting('cr.owner')::uuid,'moon')$$,
  '42501','permission denied for function app_bot_status','authenticated cannot read the app status');
select throws_ok($$select atum_private.canonical_room_record(current_setting('cr.owner')::uuid,
  null,current_setting('cr.agent')::uuid,'!authenticated:atum.example')$$,
  '42501','permission denied for schema atum_private','authenticated cannot record a mapping');
reset role;

select * from finish();
rollback;
