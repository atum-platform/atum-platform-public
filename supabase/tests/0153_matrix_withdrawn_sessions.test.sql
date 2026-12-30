begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(108);

-- Public launch G4-09·DA: forged identities and stale sessions can't run tools anywhere in
-- the domain's authority. This pins, at the current head of every function that admits
-- tool work (enrollment, finish, the answering lease, invocations local and app, provider
-- dispatch and agent identity), that a principal named by a caller never reaches another
-- person's executor, agent or invocation, and that a revoked, expired, suspended, retired or
-- unlinked session admits nothing. It also proves 0153's two durable withdrawals: a
-- suspension withdraws the principal's executors (restoring it revives none), and a
-- withdrawn executor releases its answering lease at once.

-- ── Surface ─────────────────────────────────────────────────────────────────────────────
select has_function('atum_private','release_withdrawn_executor_lease',array[]::text[],'the lease release trigger function exists');
select has_function('atum_private','fence_suspended_principal_executors',array[]::text[],'the suspension fence trigger function exists');
select has_trigger('atum','matrix_executors','matrix_executor_withdrawn_lease','a withdrawn executor releases its lease');
select has_trigger('atum','principals','principals_suspend_matrix_executors','a suspension withdraws the principal''s executors');
select ok(not has_function_privilege(r,f,'EXECUTE'),f||' cannot be called by '||r)
  from unnest(array['atum_private.release_withdrawn_executor_lease()','atum_private.fence_suspended_principal_executors()']) f,
    unnest(array['public','anon','authenticated','service_role']) r;
select is((select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace
  where n.nspname='atum_private' and p.proname in ('release_withdrawn_executor_lease','fence_suspended_principal_executors')
  and not exists (select 1 from unnest(coalesce(p.proconfig,'{}')) c where c like 'search_path=%pg_temp')), 0::bigint,
  'both functions search pg_temp last');

-- ── Fixtures ────────────────────────────────────────────────────────────────────────────
-- A has its default agent X and a second agent X2, made through 0146's creation path; B
-- has its default agent Y. A1, A2 serve X; A3 and A8 serve X2; A4 serves X with an ended
-- session; B1 serves Y.
select set_config('t.a',atum.matrix_resolve_principal('https://g409.example','g409-a')->>'principal',true);
select set_config('t.b',atum.matrix_resolve_principal('https://g409.example','g409-b')->>'principal',true);
select set_config('t.x',atum.matrix_assign_agent(current_setting('t.a')::uuid,'https://g409.example','g409-agent-x','@g409-x:example')::text,true);
select set_config('t.y',atum.matrix_assign_agent(current_setting('t.b')::uuid,'https://g409.example','g409-agent-y','@g409-y:example')::text,true);
select set_config('t.req',gen_random_uuid()::text,true);
select set_config('t.x2user','@'||(atum.matrix_agent_create_begin(current_setting('t.a')::uuid,current_setting('t.req')::uuid,'Second')
  ->>'username')||':example',true);
select set_config('t.x2entry',atum.matrix_agent_create_finish(current_setting('t.a')::uuid,current_setting('t.req')::uuid,
  'https://g409.example','g409-agent-x2',current_setting('t.x2user'))->>'agent',true);
select set_config('t.x2',current_setting('t.x2entry')::jsonb->>'principal',true);
select set_config('t.x2s',current_setting('t.x2entry')::jsonb->>'id',true);
select set_config('t.xs',(select id::text from atum.assistants where principal=current_setting('t.x')::uuid),true);
select set_config('t.a1','15300000-0000-4000-8000-0000000000a1',true);
select set_config('t.a2','15300000-0000-4000-8000-0000000000a2',true);
select set_config('t.a3','15300000-0000-4000-8000-0000000000a3',true);
select set_config('t.a4','15300000-0000-4000-8000-0000000000a4',true);
select set_config('t.a8','15300000-0000-4000-8000-0000000000a8',true);
select set_config('t.b1','15300000-0000-4000-8000-0000000000b1',true);
insert into atum.matrix_executors(id,owner,agent,device,operation_id,state,session_id,expires_at) values
  (current_setting('t.a1')::uuid,current_setting('t.a')::uuid,current_setting('t.x')::uuid,'G409-A1',gen_random_uuid(),'active','SessA1',clock_timestamp()+interval '1 hour'),
  (current_setting('t.a2')::uuid,current_setting('t.a')::uuid,current_setting('t.x')::uuid,'G409-A2',gen_random_uuid(),'active','SessA2',clock_timestamp()+interval '1 hour'),
  (current_setting('t.a3')::uuid,current_setting('t.a')::uuid,current_setting('t.x2')::uuid,'G409-A3',gen_random_uuid(),'active','SessA3',clock_timestamp()+interval '1 hour'),
  (current_setting('t.a4')::uuid,current_setting('t.a')::uuid,current_setting('t.x')::uuid,'G409-A4',gen_random_uuid(),'active','SessA4',clock_timestamp()-interval '1 second'),
  (current_setting('t.a8')::uuid,current_setting('t.a')::uuid,current_setting('t.x2')::uuid,'G409-A8',gen_random_uuid(),'active','SessA8',clock_timestamp()+interval '1 hour'),
  (current_setting('t.b1')::uuid,current_setting('t.b')::uuid,current_setting('t.y')::uuid,'G409-B1',gen_random_uuid(),'active','SessB1',clock_timestamp()+interval '1 hour');
create function pg_temp.inv(op text,ex text,ev text,extra jsonb default '{}'::jsonb) returns jsonb language sql immutable as $$
  select jsonb_build_object('operation',op,'executorId',ex,'roomId','!g409:example','eventId',ev,
    'requestHash',repeat('a',64),'senderDevice','OWNER-PHONE')||extra $$;
create function pg_temp.lease(op text,ex text,extra jsonb default '{"protocol":2}'::jsonb) returns jsonb language sql immutable as $$
  select jsonb_build_object('operation',op,'executorId',ex)||extra $$;
select ok((atum.matrix_executor_lease(current_setting('t.a')::uuid,pg_temp.lease('acquire',current_setting('t.a1')))->>'held')::boolean,
  'A1 holds X''s answering lease (protocol 2)');
select set_config('t.token',(select token::text from atum_private.matrix_executor_leases where agent=current_setting('t.x')::uuid),true);
select set_config('t.ev1',atum.matrix_invocation(current_setting('t.a')::uuid,pg_temp.inv('claim',current_setting('t.a1'),'$ev1',
  jsonb_build_object('protocol',2,'admission','automatic','leaseToken',current_setting('t.token'))))->>'invocationId',true);
select is(atum.matrix_invocation(current_setting('t.a')::uuid,pg_temp.inv('dispatch',current_setting('t.a1'),'$ev1',
  jsonb_build_object('protocol',2,'admission','automatic','leaseToken',current_setting('t.token'),'invocationId',current_setting('t.ev1'))))->>'state',
  'dispatched','A1 claims and dispatches an automatic turn under its term');

-- ── A principal a caller names never acts on someone else's authority ──────────────────
select throws_ok(format('select atum.matrix_executor_lease(%L,%L)',current_setting('t.b'),pg_temp.lease('acquire',current_setting('t.a1'))),
  'P0001','matrix_denied','B cannot take X''s lease with A''s executor');
select throws_ok(format('select atum.matrix_executor_lease(%L,%L)',current_setting('t.b'),
  pg_temp.lease('release',current_setting('t.a1'),jsonb_build_object('protocol',2,'leaseToken',current_setting('t.token')))),
  'P0001','matrix_denied','B cannot release it, even with its term token');
select throws_ok(format('select atum.matrix_invocation(%L,%L)',current_setting('t.b'),pg_temp.inv('claim',current_setting('t.a1'),'$forged')),
  'P0001','matrix_denied','B cannot claim with A''s executor');
select throws_ok(format('select atum.matrix_invocation(%L,%L)',current_setting('t.b'),pg_temp.inv('claim',current_setting('t.a1'),'$forged',
  '{"protocol":2,"admission":"interactive"}')),'P0001','matrix_denied','nor an interactive turn');
select throws_ok(format('select atum.matrix_invocation(%L,%L)',current_setting('t.b'),pg_temp.inv('complete',current_setting('t.a1'),'$ev1',
  jsonb_build_object('invocationId',current_setting('t.ev1')))),'P0001','matrix_denied','nor complete A''s dispatched turn with its fence');
select throws_ok(format('select atum.matrix_agent_identity(%L,%L)',current_setting('t.b'),current_setting('t.a1')),
  'P0001','matrix_denied','B cannot initialize X''s identity with A''s executor');
select throws_ok(format('select atum.matrix_executor_begin(%L,%L,''revoke'')',current_setting('t.b'),current_setting('t.a1')),
  'P0001','matrix_denied','B cannot withdraw A''s executor');
select throws_ok(format('select atum.matrix_executor_begin(%L,%L,''enroll'')',current_setting('t.b'),current_setting('t.a1')),
  'P0001','matrix_denied','nor re-issue its session');
select throws_ok(format('select atum.matrix_executor_finish(%L,%L,%L,''SessA1'',%L)',current_setting('t.b'),current_setting('t.a1'),
  (select operation_id from atum.matrix_executors where id=current_setting('t.a1')::uuid),clock_timestamp()+interval '30 minutes'),
  'P0001','matrix_denied','nor finish an operation on it');
select throws_ok(format('select atum.matrix_executor_revoked(%L,%L,''SessA1'')',current_setting('t.b'),current_setting('t.a1')),
  'P0001','matrix_denied','nor mark its session revoked');
select throws_ok(format('select atum.matrix_agent_executor_begin(%L,%L,%L,''enroll'')',current_setting('t.a'),current_setting('t.y'),
  gen_random_uuid()),'P0001','matrix_denied','A cannot enroll an executor for B''s agent');
select is((select state from atum.matrix_executors where id=current_setting('t.a1')::uuid),'active','A1 is untouched by B''s attempts');
select is(atum.matrix_agent_invocation_result(current_setting('t.b')::uuid,current_setting('t.x')::uuid,'!g409:example','$ev1',repeat('a',64)),
  '{"state":"unknown"}'::jsonb,'B recovering A''s turn by naming X learns nothing');
select throws_ok(format('select atum.matrix_read_agent_definition(%L,%L)',current_setting('t.b'),current_setting('t.xs')),
  'P0001','matrix_not_found','B cannot read X''s definition');
select throws_ok(format('select atum.matrix_write_agent_pet(%L,%L,0,%L)',current_setting('t.b'),current_setting('t.xs'),
  '{"ref":null,"enabled":false,"scale":1}'),'P0001','matrix_not_found','nor change X''s pet');
select throws_ok(format('select atum.matrix_agent_retire(%L,%L)',current_setting('t.b'),current_setting('t.x2s')),
  'P0001','matrix_not_found','nor retire X2');
select ok(not (atum.matrix_agents_projection(current_setting('t.b')::uuid)::text ~ current_setting('t.x')
  or atum.matrix_agents_projection(current_setting('t.b')::uuid)::text ~ current_setting('t.x2')),'B''s roster names none of A''s agents');
select throws_ok(format('select atum.matrix_invocation(%L,%L)',current_setting('t.a'),pg_temp.inv('claim',current_setting('t.a2'),'$field',
  jsonb_build_object('protocol',2,'admission','interactive','owner',current_setting('t.b')))),'P0001','matrix_invalid',
  'an owner field in an invocation is refused');
select throws_ok(format('select atum.matrix_executor_lease(%L,%L)',current_setting('t.a'),
  pg_temp.lease('acquire',current_setting('t.a2'),jsonb_build_object('owner',current_setting('t.b')))),
  'P0001','matrix_invalid','an owner field in a lease request is refused');

-- ── A session that has ended admits nothing ─────────────────────────────────────────────
select throws_ok(format('select atum.matrix_executor_lease(%L,%L)',current_setting('t.a'),pg_temp.lease('acquire',current_setting('t.a4'))),
  'P0001','matrix_denied','an executor whose session ended cannot take a lease');
select throws_ok(format('select atum.matrix_invocation(%L,%L)',current_setting('t.a'),pg_temp.inv('claim',current_setting('t.a4'),'$expired',
  '{"protocol":2,"admission":"interactive"}')),'P0001','matrix_denied','nor claim a turn');
select throws_ok(format('select atum.matrix_agent_identity(%L,%L)',current_setting('t.a'),current_setting('t.a4')),
  'P0001','matrix_denied','nor initialize its agent''s identity');

-- ── A revoked executor holds nothing, and its lease is released at once (0153) ─────────
select is(atum.matrix_executor_begin(current_setting('t.a')::uuid,current_setting('t.a1')::uuid,'revoke')->>'action','revoke',
  'A withdraws A1: its known session is to be revoked');
select ok(not exists(select 1 from atum_private.matrix_executor_leases where executor=current_setting('t.a1')::uuid),
  'A1''s lease was released in the same transaction');
select ok((atum.matrix_executor_lease(current_setting('t.a')::uuid,pg_temp.lease('acquire',current_setting('t.a2')))->>'held')::boolean,
  'so A2 takes X''s lease at once, not after the old term lapses');
select throws_ok(format('select atum.matrix_executor_lease(%L,%L)',current_setting('t.a'),
  pg_temp.lease('acquire',current_setting('t.a1'),jsonb_build_object('protocol',2,'leaseToken',current_setting('t.token')))),
  'P0001','matrix_denied','A1 cannot renew its old term');
select throws_ok(format('select atum.matrix_executor_lease(%L,%L)',current_setting('t.a'),
  pg_temp.lease('release',current_setting('t.a1'),jsonb_build_object('protocol',2,'leaseToken',current_setting('t.token')))),
  'P0001','matrix_denied','nor release anything');
-- X has a v2 boundary, so 0148 refuses protocol 1 here before the executor check; the
-- protocol 2 cases next are refused by A1's withdrawal alone.
select throws_ok(format('select atum.matrix_invocation(%L,%L)',current_setting('t.a'),pg_temp.inv('claim',current_setting('t.a1'),'$ev2')),
  'P0001','matrix_denied','A1 cannot claim a turn with protocol 1');
select throws_ok(format('select atum.matrix_invocation(%L,%L)',current_setting('t.a'),pg_temp.inv('claim',current_setting('t.a1'),'$ev2',
  '{"protocol":2,"admission":"interactive"}')),'P0001','matrix_denied','nor an interactive turn');
select throws_ok(format('select atum.matrix_invocation(%L,%L)',current_setting('t.a'),pg_temp.inv('claim',current_setting('t.a1'),'$ev2',
  jsonb_build_object('protocol',2,'admission','automatic','leaseToken',current_setting('t.token')))),'P0001','matrix_denied','nor an automatic turn');
select throws_ok(format('select atum.matrix_invocation(%L,%L)',current_setting('t.a'),pg_temp.inv('complete',current_setting('t.a1'),'$ev1',
  jsonb_build_object('invocationId',current_setting('t.ev1')))),'P0001','matrix_denied','nor record its dispatched turn as complete');
select throws_ok(format('select atum.matrix_agent_identity(%L,%L)',current_setting('t.a'),current_setting('t.a1')),
  'P0001','matrix_denied','nor initialize X''s identity');
select throws_ok(format('select atum.matrix_executor_begin(%L,%L,''enroll'')',current_setting('t.a'),current_setting('t.a1')),
  'P0001','matrix_denied','nor re-issue its session: a revoked UUID stays tombstoned');
select is(atum.matrix_executor_finish(current_setting('t.a')::uuid,current_setting('t.a1')::uuid,
  (select operation_id from atum.matrix_executors where id=current_setting('t.a1')::uuid),'SessA1',clock_timestamp()+interval '30 minutes'),
  false,'a late finish never makes it active again');
select lives_ok(format('select atum.matrix_executor_revoked(%L,%L,''SessA1'')',current_setting('t.a'),current_setting('t.a1')),
  'its MAS session revoked, it becomes terminal');
select is((select state from atum.matrix_executors where id=current_setting('t.a1')::uuid),'revoked','A1 is revoked for good');
select is((select state from atum.matrix_invocations where fence=current_setting('t.ev1')::uuid),'dispatched',
  'its dispatched turn stays dispatched: never permission to run again elsewhere');
select throws_ok(format('select atum.matrix_invocation(%L,%L)',current_setting('t.a'),pg_temp.inv('claim',current_setting('t.a2'),'$ev1',
  jsonb_build_object('protocol',2,'admission','automatic','leaseToken',
    (select token::text from atum_private.matrix_executor_leases where agent=current_setting('t.x')::uuid)))),'P0001','matrix_denied',
  'and the new holder cannot take that turn over');

-- ── Suspending the owner withdraws every session; restoring it revives none (0153) ──────
select set_config('t.a7',gen_random_uuid()::text,true);
select set_config('t.a7op',atum.matrix_executor_begin(current_setting('t.a')::uuid,current_setting('t.a7')::uuid,'enroll')->>'operationId',true);
select is((select state from atum.matrix_executors where id=current_setting('t.a7')::uuid),'creating','A7''s enrollment is in flight');
select set_config('t.a3op',atum.matrix_agent_executor_begin(current_setting('t.a')::uuid,current_setting('t.x2')::uuid,
  current_setting('t.a3')::uuid,'enroll')->>'operationId',true);
select is((select state from atum.matrix_executors where id=current_setting('t.a3')::uuid),'rotating','and A3''s session re-issue');
update atum.principals set state='suspended' where id=current_setting('t.a')::uuid;
select is((select array_agg(state order by id) from atum.matrix_executors where id in (current_setting('t.a3')::uuid,current_setting('t.a7')::uuid)),
  array['revoking','revoking'],'a creation and a re-issue in flight are withdrawn too');
select is(atum.matrix_executor_finish(current_setting('t.a')::uuid,current_setting('t.a7')::uuid,current_setting('t.a7op')::uuid,
  'SessA7',clock_timestamp()+interval '30 minutes'),false,'the creation''s late finish records its session, never activates it');
select is(atum.matrix_executor_finish(current_setting('t.a')::uuid,current_setting('t.a3')::uuid,current_setting('t.a3op')::uuid,
  'SessA3',clock_timestamp()+interval '30 minutes'),false,'nor does the re-issue''s');
select is((select array_agg(state order by id) from atum.matrix_executors where id in (current_setting('t.a2')::uuid,current_setting('t.a8')::uuid)),
  array['revoking','revoking'],'A''s running executors of both agents are withdrawn with the suspension');
select ok((select bool_and(expires_at is null) from atum.matrix_executors where id in (current_setting('t.a2')::uuid,current_setting('t.a8')::uuid)),
  'with no expiry left');
select ok(not exists(select 1 from atum_private.matrix_executor_leases where owner=current_setting('t.a')::uuid),'and A''s leases released');
select is((select state from atum.matrix_executors where id=current_setting('t.b1')::uuid),'active','B''s executor is untouched');
select throws_ok($$select atum.matrix_resolve_principal('https://g409.example','g409-a')$$,'P0001','matrix_denied',
  'a suspended person''s token resolves to no principal');
select throws_ok(format('select atum.matrix_executor_lease(%L,%L)',current_setting('t.a'),pg_temp.lease('acquire',current_setting('t.a2'))),
  'P0001','matrix_denied','no lease while suspended');
select throws_ok(format('select atum.matrix_invocation(%L,%L)',current_setting('t.a'),pg_temp.inv('claim',current_setting('t.a3'),'$ev3',
  '{"protocol":2,"admission":"interactive"}')),'P0001','matrix_denied','no turn while suspended');
select throws_ok(format('select atum.matrix_executor_begin(%L,%L,''enroll'')',current_setting('t.a'),gen_random_uuid()),
  'P0001','matrix_denied','no new executor while suspended');
select throws_ok(format('select atum.matrix_agent_create_begin(%L,%L,''Third'')',current_setting('t.a'),gen_random_uuid()),
  'P0001','matrix_denied','no new agent while suspended');
select throws_ok(format('select atum.matrix_read_agent_definition(%L,%L)',current_setting('t.a'),current_setting('t.xs')),
  'P0001','matrix_denied','no definition read while suspended');
select is(atum.matrix_executor_begin(current_setting('t.a')::uuid,current_setting('t.a2')::uuid,'revoke')->>'action','revoke',
  'withdrawal still works: the operator drain revokes A2''s known session');
select lives_ok(format('select atum.matrix_executor_revoked(%L,%L,''SessA2'')',current_setting('t.a'),current_setting('t.a2')),
  'and marks it terminal');
update atum.principals set state='active' where id=current_setting('t.a')::uuid;
select is((select state from atum.matrix_executors where id=current_setting('t.a8')::uuid),'revoking',
  'restoring A revives no session issued before the suspension');
select throws_ok(format('select atum.matrix_invocation(%L,%L)',current_setting('t.a'),pg_temp.inv('claim',current_setting('t.a8'),'$ev3',
  '{"protocol":2,"admission":"interactive"}')),'P0001','matrix_denied','A8 cannot claim after the restore');
select throws_ok(format('select atum.matrix_executor_lease(%L,%L)',current_setting('t.a'),pg_temp.lease('acquire',current_setting('t.a8'))),
  'P0001','matrix_denied','nor take a lease');
select throws_ok(format('select atum.matrix_agent_executor_begin(%L,%L,%L,''enroll'')',current_setting('t.a'),current_setting('t.x2'),
  current_setting('t.a8')),'P0001','matrix_denied','nor re-issue its session');
select set_config('t.a5',gen_random_uuid()::text,true);
select set_config('t.a5op',atum.matrix_executor_begin(current_setting('t.a')::uuid,current_setting('t.a5')::uuid,'enroll')->>'operationId',true);
select ok(current_setting('t.a5op') is not null,'a new executor enrolls after the restore: a deliberate new registration');
select is(atum.matrix_executor_finish(current_setting('t.a')::uuid,current_setting('t.a5')::uuid,current_setting('t.a5op')::uuid,
  'SessA5',clock_timestamp()+interval '30 minutes'),true,'and becomes active for X');
select set_config('t.a6',gen_random_uuid()::text,true);
select set_config('t.a6op',atum.matrix_agent_executor_begin(current_setting('t.a')::uuid,current_setting('t.x2')::uuid,
  current_setting('t.a6')::uuid,'enroll')->>'operationId',true);
select is(atum.matrix_executor_finish(current_setting('t.a')::uuid,current_setting('t.a6')::uuid,current_setting('t.a6op')::uuid,
  'SessA6',clock_timestamp()+interval '30 minutes'),true,'another new executor becomes active for X2');

-- ── Suspending an agent withdraws only that agent's sessions (0153) ─────────────────────
select ok((atum.matrix_executor_lease(current_setting('t.a')::uuid,pg_temp.lease('acquire',current_setting('t.a5')))->>'held')::boolean,
  'A5 holds X''s lease');
select ok((atum.matrix_executor_lease(current_setting('t.a')::uuid,pg_temp.lease('acquire',current_setting('t.a6')))->>'held')::boolean,
  'A6 holds X2''s lease');
update atum.principals set state='suspended' where id=current_setting('t.x')::uuid;
select is((select state from atum.matrix_executors where id=current_setting('t.a5')::uuid),'revoking','suspending X withdraws A5');
select ok(not exists(select 1 from atum_private.matrix_executor_leases where agent=current_setting('t.x')::uuid),'and releases X''s lease');
select is((select state from atum.matrix_executors where id=current_setting('t.a6')::uuid),'active','X2''s executor is untouched');
select ok(exists(select 1 from atum_private.matrix_executor_leases where agent=current_setting('t.x2')::uuid and executor=current_setting('t.a6')::uuid),
  'and so is X2''s lease');
select is(atum.matrix_invocation(current_setting('t.a')::uuid,pg_temp.inv('claim',current_setting('t.a6'),'$ev6',
  '{"protocol":2,"admission":"interactive"}'))->>'state','claimed','A6 still answers for X2');
update atum.principals set state='active' where id=current_setting('t.x')::uuid;
select throws_ok(format('select atum.matrix_invocation(%L,%L)',current_setting('t.a'),pg_temp.inv('claim',current_setting('t.a5'),'$ev5',
  '{"protocol":2,"admission":"interactive"}')),'P0001','matrix_denied','restoring X revives no session of its own either');

-- ── A retired agent's sessions (0146), pinned here ──────────────────────────────────────
select is(atum.matrix_agent_retire(current_setting('t.a')::uuid,current_setting('t.x2s')::uuid)->>'status','retired','A retires X2');
select is((select state from atum.matrix_executors where id=current_setting('t.a6')::uuid),'revoking','its executor is withdrawn');
select ok(not exists(select 1 from atum_private.matrix_executor_leases where agent=current_setting('t.x2')::uuid),'its lease released');
select throws_ok(format('select atum.matrix_invocation(%L,%L)',current_setting('t.a'),pg_temp.inv('dispatch',current_setting('t.a6'),'$ev6',
  (select jsonb_build_object('protocol',2,'admission','interactive','invocationId',fence::text) from atum.matrix_invocations
    where event='$ev6' and agent=current_setting('t.x2')::uuid))),'P0001','matrix_denied','its claimed turn can never be dispatched');

-- ── App proxies: a suspended proxy or a withdrawn link admits nothing ────────────────────
-- An eligible, uncohorted app and one person's own ready link, built through the
-- canonical consent functions, as 0150's test does.
select set_config('t.app',gen_random_uuid()::text,true);
select set_config('t.ver',gen_random_uuid()::text,true);
insert into atum.apps(id,slug,display_name,verification_tier)
  values(current_setting('t.app')::uuid,'g409-'||left(current_setting('t.app'),8),'G409 proxy','unverified');
insert into atum.app_versions(id,app_id,version,runtime_kind,protocol_version,config_digest,status,conformance_status,conformance_evidence_digest)
  values(current_setting('t.ver')::uuid,current_setting('t.app')::uuid,'1.0.0','internal',2,repeat('1',64),'approved','passed',repeat('2',64));
update atum.apps set active_version_id=current_setting('t.ver')::uuid,status='active',launch_policy='linked_only',connection_required=true
  where id=current_setting('t.app')::uuid;
insert into atum.app_claim_return_uris(app_id,app_version_id,return_uri)
  values(current_setting('t.app')::uuid,current_setting('t.ver')::uuid,'https://g409-proxy.example/linked');
select atum.configure_app_launch_eligibility(current_setting('t.app')::uuid,true,'G409 disposable proof',false);
select set_config('t.p',atum.matrix_resolve_principal('https://g409.example','g409-proxy-owner')->>'principal',true);
select set_config('t.init',atum.matrix_issue_app_link_initiation_v2(current_setting('t.p')::uuid,current_setting('t.app')::uuid,'desktop',
  repeat('a',64),repeat('b',64),'http://127.0.0.1:54321/atum/app-link/'||repeat('C',43),120,1800)->>'initiation_id',true);
select atum.bind_app_link_initiation_v2(repeat('a',64),repeat('b',64));
select set_config('t.claim',atum.create_bound_app_claim(current_setting('t.app')::uuid,current_setting('t.ver')::uuid,
  repeat('E',43),gen_random_uuid()::text,600,'https://g409-proxy.example/linked',repeat('c',64),repeat('d',64),repeat('b',64))->>'claim_id',true);
select atum.matrix_attach_app_claim(repeat('c',64),repeat('e',64));
select atum.matrix_confirm_app_link(current_setting('t.p')::uuid,current_setting('t.app')::uuid,current_setting('t.init')::uuid,repeat('e',64));
update atum.app_claim_lifecycle_outbox set delivered_at=clock_timestamp() where claim_id=current_setting('t.claim')::uuid;
select set_config('t.puser','@'||(atum.matrix_app_proxy_provision_begin(current_setting('t.p')::uuid,current_setting('t.app')::uuid)
  ->>'username')||':example',true);
select set_config('t.proxy',atum.matrix_app_proxy_provision_finish(current_setting('t.p')::uuid,current_setting('t.app')::uuid,
  'https://g409.example','g409-proxy-mas',current_setting('t.puser'))->>'agentPrincipal',true);
create function pg_temp.proxy_executor(who uuid,ex uuid,session text) returns boolean language plpgsql as $$
declare b jsonb;
begin
  b:=atum.matrix_app_executor_begin(who,current_setting('t.app')::uuid,current_setting('t.ver')::uuid,ex,'enroll');
  return atum.matrix_executor_finish(who,ex,(b->>'operationId')::uuid,session,clock_timestamp()+interval '30 minutes');
end $$;
select set_config('t.p1',gen_random_uuid()::text,true);
select ok(pg_temp.proxy_executor(current_setting('t.p')::uuid,current_setting('t.p1')::uuid,'SessP1'),'the owner''s proxy executor P1 is active on their ready link');
select is(atum.matrix_app_invocation(current_setting('t.p')::uuid,current_setting('t.app')::uuid,
  pg_temp.inv('claim',current_setting('t.p1'),'$app1'),current_setting('t.ver')::uuid)->>'state','claimed','P1 claims an app turn');
update atum.principals set state='suspended' where id=current_setting('t.proxy')::uuid;
select is((select state from atum.matrix_executors where id=current_setting('t.p1')::uuid),'revoking',
  'suspending the proxy''s own principal withdraws P1 (0153)');
update atum.principals set state='active' where id=current_setting('t.proxy')::uuid;
select throws_ok(format('select atum.matrix_app_invocation(%L,%L,%L,%L)',current_setting('t.p'),current_setting('t.app'),
  pg_temp.inv('claim',current_setting('t.p1'),'$app2'),current_setting('t.ver')),'P0001','matrix_denied',
  'and restoring the proxy revives no session');
select set_config('t.p2',gen_random_uuid()::text,true);
select ok(pg_temp.proxy_executor(current_setting('t.p')::uuid,current_setting('t.p2')::uuid,'SessP2'),'a new proxy executor P2 is active');
select set_config('t.app3',atum.matrix_app_invocation(current_setting('t.p')::uuid,current_setting('t.app')::uuid,
  pg_temp.inv('claim',current_setting('t.p2'),'$app3'),current_setting('t.ver')::uuid)->>'invocationId',true);
select is(atum.matrix_app_invocation(current_setting('t.p')::uuid,current_setting('t.app')::uuid,
  pg_temp.inv('dispatch',current_setting('t.p2'),'$app3',jsonb_build_object('invocationId',current_setting('t.app3'))),
  current_setting('t.ver')::uuid)->>'state','dispatched','P2 dispatches an app turn');
select is(atum.matrix_member_disconnect_app_account(current_setting('t.p')::uuid,current_setting('t.app')::uuid)->>'state','unlinked',
  'the owner withdraws the link');
select is((select state from atum.matrix_executors where id=current_setting('t.p2')::uuid),'revoking','the withdrawn link fences P2 (0139)');
select throws_ok(format('select atum.matrix_app_provider_begin(%L,%L,%L,%L,%L)',current_setting('t.p'),current_setting('t.app'),
  current_setting('t.ver'),current_setting('t.app3'),repeat('a',64)),'P0001','matrix_denied',
  'the provider is never sent the dispatched turn after the link is withdrawn');
select throws_ok(format('select atum.matrix_app_invocation(%L,%L,%L,%L)',current_setting('t.p'),current_setting('t.app'),
  pg_temp.inv('claim',current_setting('t.p2'),'$app4'),current_setting('t.ver')),'P0001','matrix_denied','and P2 claims nothing more');

-- A second person, Q, with their own ready link: suspending Q (a human) while Q's proxy
-- executor is live withdraws it, through the link (0136, 0139) and 0153 alike.
select set_config('t.q',atum.matrix_resolve_principal('https://g409.example','g409-proxy-owner-q')->>'principal',true);
select set_config('t.qinit',atum.matrix_issue_app_link_initiation_v2(current_setting('t.q')::uuid,current_setting('t.app')::uuid,'desktop',
  repeat('f',64),repeat('0',64),'http://127.0.0.1:54321/atum/app-link/'||repeat('D',43),120,1800)->>'initiation_id',true);
select atum.bind_app_link_initiation_v2(repeat('f',64),repeat('0',64));
select set_config('t.qclaim',atum.create_bound_app_claim(current_setting('t.app')::uuid,current_setting('t.ver')::uuid,
  repeat('F',43),gen_random_uuid()::text,600,'https://g409-proxy.example/linked',repeat('1',64),repeat('2',64),repeat('0',64))->>'claim_id',true);
select atum.matrix_attach_app_claim(repeat('1',64),repeat('3',64));
select atum.matrix_confirm_app_link(current_setting('t.q')::uuid,current_setting('t.app')::uuid,current_setting('t.qinit')::uuid,repeat('3',64));
update atum.app_claim_lifecycle_outbox set delivered_at=clock_timestamp() where claim_id=current_setting('t.qclaim')::uuid;
select set_config('t.quser','@'||(atum.matrix_app_proxy_provision_begin(current_setting('t.q')::uuid,current_setting('t.app')::uuid)
  ->>'username')||':example',true);
select atum.matrix_app_proxy_provision_finish(current_setting('t.q')::uuid,current_setting('t.app')::uuid,
  'https://g409.example','g409-proxy-mas-q',current_setting('t.quser'));
select set_config('t.q1',gen_random_uuid()::text,true);
select ok(pg_temp.proxy_executor(current_setting('t.q')::uuid,current_setting('t.q1')::uuid,'SessQ1'),'Q''s proxy executor Q1 is active');
select is(atum.matrix_app_invocation(current_setting('t.q')::uuid,current_setting('t.app')::uuid,
  pg_temp.inv('claim',current_setting('t.q1'),'$q1'),current_setting('t.ver')::uuid)->>'state','claimed','Q1 claims an app turn');
update atum.principals set state='suspended' where id=current_setting('t.q')::uuid;
select is((select state from atum.matrix_executors where id=current_setting('t.q1')::uuid),'revoking',
  'suspending the person withdraws their proxy''s executor');
update atum.principals set state='active' where id=current_setting('t.q')::uuid;
select is(atum.matrix_app_connection_state(current_setting('t.q')::uuid,current_setting('t.app')::uuid)->>'state','unlinked',
  'their link was withdrawn with the suspension (0136)');
select is((select state from atum.matrix_executors where id=current_setting('t.q1')::uuid),'revoking','restoring Q revives no proxy session');
select throws_ok(format('select atum.matrix_app_invocation(%L,%L,%L,%L)',current_setting('t.q'),current_setting('t.app'),
  pg_temp.inv('claim',current_setting('t.q1'),'$q2'),current_setting('t.ver')),'P0001','matrix_denied','Q1 claims nothing after the restore');
select throws_ok(format('select atum.matrix_app_executor_begin(%L,%L,%L,%L,''enroll'')',current_setting('t.q'),current_setting('t.app'),
  current_setting('t.ver'),gen_random_uuid()),'P0001','matrix_denied','and no new proxy executor enrolls without a new link');

-- ── Two people stay apart throughout ────────────────────────────────────────────────────
select is((select state from atum.matrix_executors where id=current_setting('t.b1')::uuid),'active','B''s executor was never touched');
select ok((atum.matrix_executor_lease(current_setting('t.b')::uuid,pg_temp.lease('acquire',current_setting('t.b1')))->>'held')::boolean,
  'and B still answers for Y');

select * from finish();
rollback;
