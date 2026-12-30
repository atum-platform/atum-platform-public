begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

-- 0245: Matrix agents are principal-owned (owner_user_id NULL, owner_principal set), so the
-- owner-user memory functions of 0118/0119 can never see them. The principal-aware pair must
-- resolve the agent through atum_private.matrix_owned_assistant and keep 0119's CAS semantics.
-- The native harness runs as a superuser; every behavioural proof below that matters for the
-- Shell therefore runs `set local role service_role`, the role the Shell uses.

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
begin execute p_sql; return 'no error';
exception when others then return sqlstate||'/'||sqlerrm; end $$;

-- ── Fixture: two owners, a principal-owned default agent each, a created agent ──
select set_config('m.owner',(atum.matrix_resolve_principal('https://memory.example','MEM-OWNER')->>'principal'),true);
select set_config('m.other',(atum.matrix_resolve_principal('https://memory.example','MEM-OTHER')->>'principal'),true);
select set_config('m.agent',atum.matrix_assign_agent(current_setting('m.owner')::uuid,
  'https://memory.example','mem-default','@mem-default:memory.example')::text,true);
select set_config('m.other_agent',atum.matrix_assign_agent(current_setting('m.other')::uuid,
  'https://memory.example','mem-other','@mem-other:memory.example')::text,true);
select set_config('m.assistant',(select id::text from atum.assistants
  where owner_principal=current_setting('m.owner')::uuid and principal=current_setting('m.agent')::uuid),true);
select set_config('m.other_assistant',(select id::text from atum.assistants
  where owner_principal=current_setting('m.other')::uuid and principal=current_setting('m.other_agent')::uuid),true);
create temporary table m_second_begin on commit drop as
  select atum.matrix_agent_create_begin(current_setting('m.owner')::uuid,'24500000-0000-4000-8000-000000000001','Second') r;
create temporary table m_second on commit drop as
  select atum.matrix_agent_create_finish(current_setting('m.owner')::uuid,'24500000-0000-4000-8000-000000000001',
    'https://memory.example','mem-second','@'||(select r->>'username' from m_second_begin)||':memory.example') r;
select set_config('m.second',(select r->'agent'->>'id' from m_second),true);

-- ── The fixture is exactly the production shape that 0118/0119 cannot serve ──
select ok((select owner_user_id is null and owner_principal=current_setting('m.owner')::uuid and status='active'
    from atum.assistants where id=current_setting('m.assistant')::uuid),
  'the agent is principal-owned and active (owner_user_id is null)');
select is(pg_temp.err(format($$select atum.desktop_read_assistant_memory(%L,%L)$$,
    current_setting('m.owner'),current_setting('m.assistant'))),
  'P0002/assistant_not_found','the legacy owner-user read cannot see a principal-owned agent (the 404 this migration fixes)');

-- ── Privileges ──
select ok(has_function_privilege('service_role','atum.matrix_read_agent_memory(uuid,uuid)','EXECUTE')
  and has_function_privilege('service_role','atum.matrix_write_agent_memory(uuid,uuid,bigint,boolean,jsonb)','EXECUTE'),
  'service_role executes both memory functions');
select ok(not exists(select 1 from unnest(array['public','anon','authenticated']) r
    cross join unnest(array['atum.matrix_read_agent_memory(uuid,uuid)',
      'atum.matrix_write_agent_memory(uuid,uuid,bigint,boolean,jsonb)']) f(sig)
    where has_function_privilege(r,f.sig::regprocedure,'EXECUTE')),
  'public, anon and authenticated execute neither memory function');
select ok((select bool_and(prosecdef and proconfig='{"search_path=pg_catalog, pg_temp"}') from pg_proc
  where oid in ('atum.matrix_read_agent_memory(uuid,uuid)'::regprocedure,
    'atum.matrix_write_agent_memory(uuid,uuid,bigint,boolean,jsonb)'::regprocedure)),
  'both are security definer with the pinned search path');
select ok(not has_table_privilege('service_role','atum_private.assistant_memory','SELECT'),
  'memory rows stay reachable only through the functions');

-- ── As the Shell calls them: service_role ──
set local role service_role;
select atum.matrix_read_agent_memory(current_setting('m.owner')::uuid,current_setting('m.assistant')::uuid) as r0 \gset
select atum.matrix_write_agent_memory(current_setting('m.owner')::uuid,current_setting('m.assistant')::uuid,
  0,false,'{"memory":["Prefers concise updates"],"user":["Name is Raymond"]}'::jsonb) as w1 \gset
select atum.matrix_read_agent_memory(current_setting('m.owner')::uuid,current_setting('m.assistant')::uuid) as r1 \gset
select atum.matrix_write_agent_memory(current_setting('m.owner')::uuid,current_setting('m.assistant')::uuid,
  1,true,'{"memory":["second"],"user":[]}'::jsonb) as w2 \gset
reset role;

select is(:'r0'::jsonb,jsonb_build_object('assistant_id',current_setting('m.assistant'),'revision',0,
    'enabled',false,'snapshot','{"memory":[],"user":[]}'::jsonb),
  'a never-written principal-owned agent reads as revision 0, disabled, empty (the route then presents enabled=true)');
select is(:'w1'::jsonb,jsonb_build_object('assistant_id',current_setting('m.assistant'),'revision',1,
    'enabled',false,'snapshot','{"memory":["Prefers concise updates"],"user":["Name is Raymond"]}'::jsonb),
  'a write at expected revision 0 succeeds and returns revision 1 with the stored snapshot');
select is(:'r1'::jsonb,:'w1'::jsonb,'a read after the write returns exactly what the write returned');
select is(:'w2'::jsonb->>'revision','2','the next write at expected revision 1 bumps to revision 2');
select is(:'w2'::jsonb->>'enabled','true','and records the new sync flag');

-- ── CAS conflict, validation, ownership (also as service_role) ──
set local role service_role;
select pg_temp.err(format($$select atum.matrix_write_agent_memory(%L,%L,1,true,'{"memory":[],"user":[]}'::jsonb)$$,
  current_setting('m.owner'),current_setting('m.assistant'))) as stale \gset
select pg_temp.err(format($$select atum.matrix_write_agent_memory(%L,%L,5,true,'{"memory":[],"user":[]}'::jsonb)$$,
  current_setting('m.owner'),current_setting('m.assistant'))) as ahead \gset
select pg_temp.err(format($$select atum.matrix_write_agent_memory(%L,%L,0,true,'{"memory":[],"user":[]}'::jsonb)$$,
  current_setting('m.owner'),current_setting('m.second'))) as fresh_ok \gset
select pg_temp.err(format($$select atum.matrix_write_agent_memory(%L,%L,2,true,'{"memory":[],"user":[],"owner_user_id":"forged"}'::jsonb)$$,
  current_setting('m.owner'),current_setting('m.assistant'))) as forged \gset
select pg_temp.err(format($$select atum.matrix_write_agent_memory(%L,%L,-1,true,'{"memory":[],"user":[]}'::jsonb)$$,
  current_setting('m.owner'),current_setting('m.assistant'))) as negative \gset
select pg_temp.err(format($$select atum.matrix_write_agent_memory(%L,%L,2,null,'{"memory":[],"user":[]}'::jsonb)$$,
  current_setting('m.owner'),current_setting('m.assistant'))) as nullflag \gset
select pg_temp.err(format($$select atum.matrix_read_agent_memory(%L,%L)$$,
  current_setting('m.other'),current_setting('m.assistant'))) as foreign_read \gset
select pg_temp.err(format($$select atum.matrix_write_agent_memory(%L,%L,2,true,'{"memory":["steal"],"user":[]}'::jsonb)$$,
  current_setting('m.other'),current_setting('m.assistant'))) as foreign_write \gset
select pg_temp.err(format($$select atum.matrix_read_agent_memory(%L,%L)$$,
  current_setting('m.owner'),current_setting('m.agent'))) as principal_not_assistant \gset
select pg_temp.err(format($$select atum.matrix_read_agent_memory(%L,%L)$$,
  current_setting('m.owner'),'24500000-0000-4000-8000-0000000000ff')) as unknown_agent \gset
reset role;

select is(:'stale'::text,'PT409/revision_conflict','a stale expected revision is the PT409 conflict the route maps to 409');
select is(:'ahead'::text,'PT409/revision_conflict','an expected revision ahead of the row is the same conflict');
select is(:'fresh_ok'::text,'no error','another agent of the same owner has its own revision line (starts at 0)');
select is(:'forged'::text,'22023/invalid_memory','a snapshot carrying extra authority fields is refused');
select is(:'negative'::text,'22023/invalid_memory','a negative expected revision is refused');
select is(:'nullflag'::text,'22023/invalid_memory','a null sync flag is refused');
select is(:'foreign_read'::text,'P0001/matrix_not_found','another owner''s principal cannot read the agent (matrix_not_found, mapped to 404)');
select is(:'foreign_write'::text,'P0001/matrix_not_found','another owner''s principal cannot write the agent');
select is(:'principal_not_assistant'::text,'P0001/matrix_not_found','an agent principal id is not an assistant id');
select is(:'unknown_agent'::text,'P0001/matrix_not_found','an unknown assistant is not found');
select is((select revision from atum_private.assistant_memory where assistant_id=current_setting('m.assistant')::uuid),2::bigint,
  'none of the refused calls changed the stored revision');
select is((select snapshot from atum_private.assistant_memory where assistant_id=current_setting('m.assistant')::uuid),
  '{"memory":["second"],"user":[]}'::jsonb,'nor the stored snapshot');
select is((select revision from atum_private.assistant_memory where assistant_id=current_setting('m.second')::uuid),1::bigint,
  'the other agent''s independent write landed on its own row');

-- ── Inactive and non-agent targets are not found ──
update atum.assistants set status='retired' where id=current_setting('m.second')::uuid;
set local role service_role;
select pg_temp.err(format($$select atum.matrix_read_agent_memory(%L,%L)$$,
  current_setting('m.owner'),current_setting('m.second'))) as retired_read \gset
select pg_temp.err(format($$select atum.matrix_write_agent_memory(%L,%L,1,true,'{"memory":[],"user":[]}'::jsonb)$$,
  current_setting('m.owner'),current_setting('m.second'))) as retired_write \gset
reset role;
select is(:'retired_read'::text,'P0001/matrix_not_found','a retired agent reads as not found');
select is(:'retired_write'::text,'P0001/matrix_not_found','a retired agent cannot be written');

-- An app bot is bound through atum.matrix_agents(app_id) and has no assistants row: neither its
-- seeded app id nor its principal can address memory.
select is(pg_temp.err(format($$select atum.matrix_read_agent_memory(%L,%L)$$,
    current_setting('m.owner'),'00000000-0000-4000-8000-000000000002')),
  'P0001/matrix_not_found','a seeded app-bot id is not an assistant');
select is(pg_temp.err(format($$select atum.matrix_write_agent_memory(%L,%L,0,true,'{"memory":[],"user":[]}'::jsonb)$$,
    current_setting('m.owner'),'00000000-0000-4000-8000-000000000002')),
  'P0001/matrix_not_found','nor can it be written');

-- ── anon and authenticated cannot execute ──
set local role anon;
select pg_temp.err(format($$select atum.matrix_read_agent_memory(%L,%L)$$,
  current_setting('m.owner'),current_setting('m.assistant'))) as anon_read \gset
reset role;
set local role authenticated;
select pg_temp.err(format($$select atum.matrix_write_agent_memory(%L,%L,2,true,'{"memory":[],"user":[]}'::jsonb)$$,
  current_setting('m.owner'),current_setting('m.assistant'))) as auth_write \gset
reset role;
select ok(:'anon_read'::text like '42501/%','anon is refused (permission denied)');
select ok(:'auth_write'::text like '42501/%','authenticated is refused (permission denied)');

select * from finish();
rollback;
