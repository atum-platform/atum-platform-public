begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(84);

create function pg_temp.agent_create_begin(p_owner uuid,p_request uuid,p_name text) returns jsonb
language plpgsql as $$ declare r jsonb; begin
  if to_regprocedure('atum.matrix_agent_create_begin(uuid,uuid,text,boolean)') is null then
    return atum.matrix_agent_create_begin(p_owner,p_request,p_name);
  end if;
  execute 'select atum.matrix_agent_create_begin($1,$2,$3,true)' into r using p_owner,p_request,p_name;
  return r;
end $$;

-- Many local agents per person: created by request, enrolled, leased, invoked and recovered
-- per agent, retired for good, while every existing signature keeps meaning the default.
select hasnt_index('atum','matrix_agents','matrix_agents_local_owner','a person is no longer held to one local agent');
select has_function('atum','matrix_agent_executor_begin',array['uuid','uuid','uuid','text'],'enrollment can name the agent');
select has_function('atum','matrix_agent_invocation_result',array['uuid','uuid','text','text','text'],'recovery can name the agent');
select has_function('atum','matrix_agent_create_begin',array['uuid','uuid','text'],'creation begin is exposed');
select has_function('atum','matrix_agent_create_finish',array['uuid','uuid','text','text','text'],'creation finish is exposed');
select has_function('atum','matrix_agent_retire',array['uuid','uuid'],'retirement is exposed');
select has_function('atum','matrix_executor_begin',array['uuid','uuid','text'],'the default-agent enrollment keeps its signature');
select has_function('atum','matrix_invocation_result',array['uuid','text','text','text'],'the default-agent recovery keeps its signature');
select ok(has_function_privilege('service_role',f,'EXECUTE') and not has_function_privilege('anon',f,'EXECUTE')
  and not has_function_privilege('authenticated',f,'EXECUTE') and not has_function_privilege('public',f,'EXECUTE'),
  f||' is service-only')
from unnest(array['atum.matrix_agent_executor_begin(uuid,uuid,uuid,text)',
  'atum.matrix_agent_invocation_result(uuid,uuid,text,text,text)','atum.matrix_agent_create_begin(uuid,uuid,text)',
  'atum.matrix_agent_create_finish(uuid,uuid,text,text,text)','atum.matrix_agent_retire(uuid,uuid)']) f;
select ok(not has_table_privilege('service_role','atum_private.matrix_agent_create_requests','SELECT'),
  'create requests are reachable only through the functions');
select is((select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace
  where (n.nspname,p.proname) in (('atum','matrix_agent_executor_begin'),('atum','matrix_agent_invocation_result'),
    ('atum','matrix_agent_create_begin'),('atum','matrix_agent_create_finish'),('atum','matrix_agent_retire'),
    ('atum','matrix_participant_executor_begin'),('atum','matrix_participant_invocation_result'),
    ('atum','matrix_participant_invocation'),('atum','matrix_executor_finish'),('atum','matrix_assign_participant'),
    ('atum','matrix_executor_lease'),('atum','matrix_agent_provision_begin'),('atum','matrix_agents_projection'),
    ('atum_private','matrix_local_agent'),('atum_private','matrix_executor_begin'),('atum_private','matrix_invocation_result'),
    ('atum_private','matrix_agent_entry'),('atum_private','matrix_default_assistant'))
  and not exists (select 1 from unnest(coalesce(p.proconfig,'{}')) c where c like 'search_path=%pg_temp')), 0::bigint,
  'every function 0146 creates or replaces searches pg_temp last');

select set_config('test.issuer','https://many.example',true);
select set_config('test.owner',(atum.matrix_resolve_principal('https://many.example','owner')->>'principal'),true);
select set_config('test.other',(atum.matrix_resolve_principal('https://many.example','other')->>'principal'),true);
select set_config('test.fresh',(atum.matrix_resolve_principal('https://many.example','fresh')->>'principal'),true);
set local role service_role;
select set_config('test.default',atum.matrix_assign_agent(current_setting('test.owner')::uuid,
  'https://many.example','mas-default','@default:many.example')::text,true);
select set_config('test.other_default',atum.matrix_assign_agent(current_setting('test.other')::uuid,
  'https://many.example','mas-other','@other:many.example')::text,true);

-- Agent executors retain their binding invariant after the distinct no-agent
-- owner_reader kind replaces a column-wide NOT NULL with a kind-aware check.
reset role;
select throws_ok($$insert into atum.matrix_executors(id,owner,device,operation_id,state,agent)
  values('14600000-0000-4000-8000-0000000000e0',current_setting('test.owner')::uuid,
    'MANY_MISSING_AGENT','14600000-0000-4000-8000-0000000000e0','creating',null)$$,
  '23514',null,'a local executor cannot omit the agent it serves');
set local role service_role;

-- ── Creating ───────────────────────────────────────────────────────────────────────────
select throws_ok($$select atum.matrix_agent_create_begin(current_setting('test.fresh')::uuid,
  '14600000-0000-4000-8000-0000000000f1','Alfred')$$,'P0001','matrix_denied',
  'a person without their default agent cannot create another');
-- The name rules are 0192's (rule set v2): reserved names and malformed names are refused
-- with their own codes. A line break is not refused there; it is normalized to a space.
select throws_ok(format($$select atum.matrix_agent_create_begin(current_setting('test.owner')::uuid,
  '14600000-0000-4000-8000-0000000000f1',%L)$$,n),'22023','assistant_name_reserved','the name '||quote_literal(n)||' is refused')
  from unnest(array['Atum','moon','Admin','andy','BEN','taylor']) n;
select throws_ok(format($$select atum.matrix_agent_create_begin(current_setting('test.owner')::uuid,
  '14600000-0000-4000-8000-0000000000f1',%L)$$,n),'22023','assistant_name_invalid','the name '||quote_literal(n)||' is refused')
  from unnest(array[' ',repeat('x',41),e'\u200B']) n;
select throws_ok($$select atum.matrix_agent_create_begin(current_setting('test.owner')::uuid,null,'Alfred')$$,
  'P0001','matrix_invalid','a request needs its identifier');

create temporary table alfred_begin on commit drop as select atum.matrix_agent_create_begin(
  current_setting('test.owner')::uuid,'14600000-0000-4000-8000-0000000000f1',' Alfred ') as r;
select is((select r->>'state' from alfred_begin),'create','a new request asks the platform to create its account');
select ok((select r->>'username' ~ '^agent-[0-9a-f]{20}$' from alfred_begin),'the account name is random and unguessable');
select is((select r->>'displayName' from alfred_begin),'Alfred','the name is trimmed and recorded with the request');
select is((atum.matrix_agent_create_begin(current_setting('test.owner')::uuid,'14600000-0000-4000-8000-0000000000f1','Alfred')->>'username'),
  (select r->>'username' from alfred_begin),'a retried request reuses its account');
select throws_ok($$select atum.matrix_agent_create_begin(current_setting('test.owner')::uuid,
  '14600000-0000-4000-8000-0000000000f1','Bob')$$,'P0001','matrix_conflict','a request cannot change its name');
select throws_ok(format($$select atum.matrix_agent_create_finish(current_setting('test.owner')::uuid,
  '14600000-0000-4000-8000-0000000000f1','https://many.example','mas-alfred','@%s:many.example')$$,'agent-00000000000000000000'),
  'P0001','matrix_invalid','only the account reserved for the request can be bound');
select throws_ok(format($$select atum.matrix_agent_create_finish(current_setting('test.other')::uuid,
  '14600000-0000-4000-8000-0000000000f1','https://many.example','mas-alfred','@%s:many.example')$$,
  (select r->>'username' from alfred_begin)),'P0001','matrix_invalid','another person cannot bind the reserved account');

create temporary table alfred on commit drop as select atum.matrix_agent_create_finish(current_setting('test.owner')::uuid,
  '14600000-0000-4000-8000-0000000000f1','https://many.example','mas-alfred',
  '@'||(select r->>'username' from alfred_begin)||':many.example') as r;
select set_config('test.alfred',(select r->'agent'->>'principal' from alfred),true);
select set_config('test.alfred_assistant',(select r->'agent'->>'id' from alfred),true);
select is((select r->>'state' from alfred),'bound','finishing binds the new agent');
select is((select r->'agent'->>'display_name' from alfred),'Alfred','the agent has its own name');
select is((select r->'agent'->>'is_default' from alfred),'false','a created agent is never the default');
select is((select r->'agent'->>'matrixUser' from alfred),'@'||(select r->>'username' from alfred_begin)||':many.example',
  'the agent answers as its reserved Matrix user');
select is((atum.matrix_agent_create_finish(current_setting('test.owner')::uuid,'14600000-0000-4000-8000-0000000000f1',
  'https://many.example','mas-alfred','@'||(select r->>'username' from alfred_begin)||':many.example')->'agent'->>'principal'),
  current_setting('test.alfred'),'a replayed finish returns the same agent');
select is((atum.matrix_agent_create_begin(current_setting('test.owner')::uuid,'14600000-0000-4000-8000-0000000000f1','Alfred')->'agent'->>'principal'),
  current_setting('test.alfred'),'a retried request after binding returns the agent');
select throws_ok(format($$select atum.matrix_agent_create_finish(current_setting('test.owner')::uuid,
  '14600000-0000-4000-8000-0000000000f1','https://many.example','mas-someone-else','@%s:many.example')$$,
  (select r->>'username' from alfred_begin)),'P0001','matrix_conflict','a bound request cannot be rebound to another account');

select ledger.topup(current_setting('test.owner')::uuid, 60000000000, '0146-hire', '0146:hire:owner');
create temporary table baba_begin on commit drop as select pg_temp.agent_create_begin(
  current_setting('test.owner')::uuid,'14600000-0000-4000-8000-0000000000f2','Bà Ba') as r;
select set_config('test.baba',(atum.matrix_agent_create_finish(current_setting('test.owner')::uuid,'14600000-0000-4000-8000-0000000000f2',
  'https://many.example','mas-baba','@'||(select r->>'username' from baba_begin)||':many.example')->'agent'->>'principal'),true);
select is(jsonb_array_length(atum.matrix_agents_projection(current_setting('test.owner')::uuid)),3,'the roster lists every active agent');
select is((select string_agg(e->>'display_name'||':'||(e->>'is_default'),',' order by o)
  from jsonb_array_elements(atum.matrix_agents_projection(current_setting('test.owner')::uuid)) with ordinality x(e,o)),
  'Atom:true,Alfred:false,Bà Ba:false','the default comes first, then agents in order of creation');
select ok((select bool_and(e->>'matrixUser' like '@%:many.example')
  from jsonb_array_elements(atum.matrix_agents_projection(current_setting('test.owner')::uuid)) e),
  'every roster entry carries its Matrix user');
select is(jsonb_array_length(atum.matrix_agents_projection(current_setting('test.other')::uuid)),1,'another person sees only their own');
select is(atum.matrix_agent_provision_begin(current_setting('test.owner')::uuid)->>'agentPrincipal',current_setting('test.default'),
  'first sign-in still reports the default agent');
select is(atum.matrix_assign_agent(current_setting('test.owner')::uuid,'https://many.example','mas-default','@default:many.example')::text,
  current_setting('test.default'),'assigning the default agent replays it');
select throws_ok($$select atum.matrix_assign_agent(current_setting('test.owner')::uuid,
  'https://many.example','mas-second-default','@second:many.example')$$,'P0001','matrix_conflict',
  'assignment cannot replace or add a default agent');

-- ── Enrollment, lease, invocation and recovery per agent ───────────────────────────────
create temporary table e_alfred on commit drop as select atum.matrix_agent_executor_begin(current_setting('test.owner')::uuid,
  current_setting('test.alfred')::uuid,'14600000-0000-4000-8000-0000000000a1','enroll') as r;
select is((select r->>'action' from e_alfred),'create','an executor enrolls for the named agent');
select is((select r->>'agentPrincipal' from e_alfred),current_setting('test.alfred'),'it serves that agent');
select is((select r->>'userId' from e_alfred),(select r->'agent'->>'matrixUser' from alfred),'and signs in as that agent''s Matrix user');
create temporary table e_default on commit drop as select atum.matrix_executor_begin(current_setting('test.owner')::uuid,
  '14600000-0000-4000-8000-0000000000a0','enroll') as r;
select is((select r->>'agentPrincipal' from e_default),current_setting('test.default'),'unnamed enrollment serves the default agent');
select throws_ok($$select atum.matrix_agent_executor_begin(current_setting('test.owner')::uuid,
  current_setting('test.baba')::uuid,'14600000-0000-4000-8000-0000000000a1','enroll')$$,'P0001','matrix_denied',
  'an executor cannot switch agents');
select throws_ok($$select atum.matrix_agent_executor_begin(current_setting('test.other')::uuid,
  current_setting('test.alfred')::uuid,'14600000-0000-4000-8000-0000000000a9','enroll')$$,'P0001','matrix_denied',
  'another person''s agent cannot be enrolled');
select ok(atum.matrix_executor_finish(current_setting('test.owner')::uuid,'14600000-0000-4000-8000-0000000000a1',
  (select (r->>'operationId')::uuid from e_alfred),'AlfredSession',clock_timestamp()+interval '1 hour'),'the agent''s executor becomes active');
select ok(atum.matrix_executor_finish(current_setting('test.owner')::uuid,'14600000-0000-4000-8000-0000000000a0',
  (select (r->>'operationId')::uuid from e_default),'DefaultSession',clock_timestamp()+interval '1 hour'),'the default''s executor becomes active');

select is((atum.matrix_executor_lease(current_setting('test.owner')::uuid,
  '{"operation":"acquire","executorId":"14600000-0000-4000-8000-0000000000a0"}')->>'held')::boolean,true,'the default agent''s executor holds its lease');
select is((atum.matrix_executor_lease(current_setting('test.owner')::uuid,
  '{"operation":"acquire","executorId":"14600000-0000-4000-8000-0000000000a1"}')->>'held')::boolean,true,
  'another agent''s executor holds its own lease at the same time');

create temporary table claim on commit drop as select atum.matrix_invocation(current_setting('test.owner')::uuid,
  jsonb_build_object('operation','claim','roomId','!alfred:many.example','eventId','$ask','requestHash',repeat('d',64),
    'senderDevice','OWNER-PHONE','executorId','14600000-0000-4000-8000-0000000000a1')) as r;
select is((select r->>'agentPrincipal' from claim),current_setting('test.alfred'),'an invocation belongs to the executor''s agent');
select is(atum.matrix_agent_invocation_result(current_setting('test.owner')::uuid,current_setting('test.alfred')::uuid,
  '!alfred:many.example','$ask',repeat('d',64))->>'state','claimed','recovery for that agent finds it');
select is(atum.matrix_invocation_result(current_setting('test.owner')::uuid,'!alfred:many.example','$ask',repeat('d',64))->>'state',
  'unknown','recovery for the default agent does not');
select is(atum.matrix_agent_invocation_result(current_setting('test.other')::uuid,current_setting('test.alfred')::uuid,
  '!alfred:many.example','$ask',repeat('d',64))->>'state','unknown','another person cannot recover it');

-- ── Retiring ───────────────────────────────────────────────────────────────────────────
select set_config('test.default_assistant',(atum.matrix_agents_projection(current_setting('test.owner')::uuid)->0->>'id'),true);
select throws_ok($$select atum.matrix_agent_retire(current_setting('test.owner')::uuid,current_setting('test.default_assistant')::uuid)$$,
  'P0001','matrix_invalid','the default agent is never retired');
select throws_ok($$select atum.matrix_agent_retire(current_setting('test.other')::uuid,current_setting('test.alfred_assistant')::uuid)$$,
  'P0001','matrix_not_found','another person cannot retire the agent');
-- Bà Ba has an enrollment in flight when she is retired.
create temporary table e_baba on commit drop as select atum.matrix_agent_executor_begin(current_setting('test.owner')::uuid,
  current_setting('test.baba')::uuid,'14600000-0000-4000-8000-0000000000b1','enroll') as r;
select is((atum.matrix_agent_retire(current_setting('test.owner')::uuid,
  (select id from atum.assistants where principal=current_setting('test.baba')::uuid))->>'status'),'retired','an agent is retired');
select is(atum.matrix_executor_finish(current_setting('test.owner')::uuid,'14600000-0000-4000-8000-0000000000b1',
  (select (r->>'operationId')::uuid from e_baba),'BabaSession',clock_timestamp()+interval '1 hour'),false,
  'an enrollment finishing after retirement never becomes active');
select is((select state||':'||session_id from atum.matrix_executors where id='14600000-0000-4000-8000-0000000000b1'),
  'revoking:BabaSession','its session is kept for revocation');

create temporary table retired on commit drop as select atum.matrix_agent_retire(current_setting('test.owner')::uuid,
  current_setting('test.alfred_assistant')::uuid) as r;
select is((select r->'executors' from retired),'["14600000-0000-4000-8000-0000000000a1"]'::jsonb,
  'retirement lists the executors whose sessions to revoke');
select is((select (r->>'knownPending')::int from retired),1,'and how many are known in all');
select is((select state from atum.matrix_executors where id='14600000-0000-4000-8000-0000000000a1'),'revoking','its executors stop at once');
select is((select state from atum.matrix_executors where id='14600000-0000-4000-8000-0000000000a0'),'active','other agents'' executors carry on');
select is((atum.matrix_agent_retire(current_setting('test.owner')::uuid,current_setting('test.alfred_assistant')::uuid)->>'status'),
  'retired','retiring again changes nothing');
select is((select string_agg(e->>'display_name',',') from jsonb_array_elements(atum.matrix_agents_projection(current_setting('test.owner')::uuid)) e),
  'Atom','retired agents leave the roster');
select throws_ok($$select atum.matrix_executor_lease(current_setting('test.owner')::uuid,
  '{"operation":"acquire","executorId":"14600000-0000-4000-8000-0000000000a1"}')$$,'P0001','matrix_denied','a retired agent''s executor cannot lease');
select throws_ok($$select atum.matrix_invocation(current_setting('test.owner')::uuid,
  jsonb_build_object('operation','claim','roomId','!alfred:many.example','eventId','$later','requestHash',repeat('e',64),
    'senderDevice','OWNER-PHONE','executorId','14600000-0000-4000-8000-0000000000a1'))$$,'P0001','matrix_denied',
  'a retired agent cannot be invoked');
select throws_ok($$select atum.matrix_agent_executor_begin(current_setting('test.owner')::uuid,
  current_setting('test.alfred')::uuid,'14600000-0000-4000-8000-0000000000a2','enroll')$$,'P0001','matrix_denied',
  'a retired agent cannot enroll a new executor');
select is((atum.matrix_executor_begin(current_setting('test.owner')::uuid,'14600000-0000-4000-8000-0000000000a1','revoke')->>'action'),
  'revoke','a retired agent''s executor can still be revoked');
select lives_ok($$select atum.matrix_executor_revoked(current_setting('test.owner')::uuid,
  '14600000-0000-4000-8000-0000000000a1','AlfredSession')$$,'and its revocation completes');
select throws_ok($$select atum.matrix_agent_create_finish(current_setting('test.owner')::uuid,'14600000-0000-4000-8000-0000000000f9',
  'https://many.example','mas-x','@agent-x:many.example')$$,'P0001','matrix_invalid','a finish needs a begun request');

reset role;
select is((select count(*) from atum_private.matrix_executor_leases where owner=current_setting('test.owner')::uuid
  and agent=current_setting('test.alfred')::uuid),0::bigint,'a retired agent''s lease is released');
select is((select count(*) from atum_private.matrix_executor_leases where owner=current_setting('test.owner')::uuid
  and agent=current_setting('test.default')::uuid),1::bigint,'the default agent keeps its lease');

-- ── The cap ────────────────────────────────────────────────────────────────────────────
insert into atum_private.matrix_agent_create_requests(owner,request,username,display_name)
  select current_setting('test.owner')::uuid,gen_random_uuid(),'agent-'||lpad(to_hex(n),20,'0'),'Filler '||n
  from generate_series(1,48) n;
set local role service_role;
select throws_ok($$select atum.matrix_agent_create_begin(current_setting('test.owner')::uuid,
  '14600000-0000-4000-8000-0000000000fa','One too many')$$,'PT409','matrix_quota','at most 50 create requests per person');
select is(atum.matrix_agent_create_begin(current_setting('test.owner')::uuid,
  '14600000-0000-4000-8000-0000000000f1','Alfred')->>'state','bound','a retried request is not refused by the cap');
reset role;

-- ── App proxies are not assistants ─────────────────────────────────────────────────────
insert into atum.apps(id,slug,display_name,verification_tier) values
  ('14600000-0000-4000-8000-0000000000c0','matrix-many-app','Matrix many app','unverified');
insert into atum.app_versions(id,app_id,version,runtime_kind,protocol_version,config_digest,
  status,conformance_status,conformance_evidence_digest) values
  ('14600000-0000-4000-8000-0000000000c2','14600000-0000-4000-8000-0000000000c0','1.0.0','internal',2,repeat('5',64),
   'approved','passed',repeat('6',64));
update atum.apps set active_version_id='14600000-0000-4000-8000-0000000000c2',status='active'
  where id='14600000-0000-4000-8000-0000000000c0';
select set_config('test.installation',(select installation_id::text from
  atum.matrix_app_installation(current_setting('test.owner')::uuid,'14600000-0000-4000-8000-0000000000c0')),true);
insert into atum.principals(id,kind) values ('14600000-0000-4000-8000-0000000000c1','app');
insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user,app_id,installation_id) values
  (current_setting('test.owner')::uuid,'14600000-0000-4000-8000-0000000000c1','https://many.example','mas-app',
   '@app:many.example','14600000-0000-4000-8000-0000000000c0',current_setting('test.installation')::uuid);
select is((select count(*) from atum.assistants where principal='14600000-0000-4000-8000-0000000000c1'),0::bigint,
  'an app proxy binding creates no assistant');

select * from finish();
rollback;
