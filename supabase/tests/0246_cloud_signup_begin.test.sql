-- 0246: cloud at sign-up. The DEFAULT agent gets the 0233 lifecycle row so the controller creates its room.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
begin execute p_sql; return 'no error';
exception when others then return sqlstate||'/'||sqlerrm||'/'; end $$;
create function pg_temp.err_detail(p_sql text) returns text language plpgsql as $$
declare d text;
begin execute p_sql; return 'no error';
exception when others then get stacked diagnostics d = pg_exception_detail; return sqlerrm||'/'||coalesce(d,''); end $$;

-- ── Fixture: offer, the one cloud disclosure (v1), controller, owner A with default + created agent, owner B ──
insert into atum.cloud_trial_offers(
  version,disclosure_version,enabled,model_alias,model_micro_protons,compute_seconds,concurrent_tasks)
values(246,1,true,'default',3000,120,1);
insert into atum_private.cloud_disclosures(kind,version,active) values('cloud',1,true);
insert into atum_private.cloud_controllers(id,active,capacity)
values('24600000-0000-4000-8000-000000000001',true,6);
insert into atum_private.cloud_controller_credentials(controller,digest)
values('24600000-0000-4000-8000-000000000001',repeat('d',64));
select set_config('s.a',atum.matrix_resolve_principal('https://signup.test/','SIGNUP-OWNER-A')->>'principal',true);
select set_config('s.b',atum.matrix_resolve_principal('https://signup.test/','SIGNUP-OWNER-B')->>'principal',true);
select set_config('s.a_agent',atum.matrix_assign_agent(current_setting('s.a')::uuid,
  'https://signup.test/','signup-a','@signup-a:signup.test')::text,true);
select set_config('s.b_agent',atum.matrix_assign_agent(current_setting('s.b')::uuid,
  'https://signup.test/','signup-b','@signup-b:signup.test')::text,true);
select set_config('s.req','24600000-0000-4000-8000-0000000000a1',true);
select set_config('s.req2','24600000-0000-4000-8000-0000000000a2',true);
select set_config('s.reqb','24600000-0000-4000-8000-0000000000b1',true);

select ok((select is_default and status='active' from atum.assistants
    where owner_principal=current_setting('s.a')::uuid and principal=current_setting('s.a_agent')::uuid),
  'fixture: the first agent is the active default assistant');

-- A created (non-default) agent for owner A, enrolled under its own request.
create temporary table s_second_begin on commit drop as
  select atum.matrix_agent_create_begin(current_setting('s.a')::uuid,current_setting('s.req2')::uuid,'Second') r;
create temporary table s_second on commit drop as
  select atum.matrix_agent_create_finish(current_setting('s.a')::uuid,current_setting('s.req2')::uuid,
    'https://signup.test/','SIGNUP-SECOND','@'||(select r->>'username' from s_second_begin)||':signup.test') r;
select set_config('s.second',(select r->'agent'->>'principal' from s_second),true);
select ok((select not is_default from atum.assistants where principal=current_setting('s.second')::uuid),
  'fixture: the created agent is not the default');

-- ── Shape and privileges ──
select has_function('atum','cloud_signup_begin',array['uuid','uuid','integer','uuid'],'the sign-up function exists');
select ok(has_function_privilege('service_role','atum.cloud_signup_begin(uuid,uuid,integer,uuid)','EXECUTE'),
  'service_role executes it');
select ok(not exists(select 1 from unnest(array['public','anon','authenticated']) r
    where has_function_privilege(r,'atum.cloud_signup_begin(uuid,uuid,integer,uuid)'::regprocedure,'EXECUTE')),
  'public, anon and authenticated do not');
select ok((select prosecdef and proconfig='{"search_path=pg_catalog, pg_temp"}' from pg_proc
  where oid='atum.cloud_signup_begin(uuid,uuid,integer,uuid)'::regprocedure),
  'it is security definer with the pinned search path');

-- ── Entitlement + enrollments, as the Shell does them: trial accept, then the cloud enrollment ──
select atum.cloud_trial_decide(current_setting('s.a')::uuid,gen_random_uuid(),'accept',246,1);
select atum.cloud_trial_decide(current_setting('s.b')::uuid,gen_random_uuid(),'accept',246,1);

-- ── cloud_signup_eligible: only a fresh default agent ──
-- Keep the local predecessor path covered alongside 0484's born-cloud path.
update atum.matrix_agents set answering_mode='local' where principal=current_setting('s.a_agent')::uuid;
select has_function('atum','cloud_signup_eligible',array['uuid','uuid'],'the eligibility read exists');
select ok(has_function_privilege('service_role','atum.cloud_signup_eligible(uuid,uuid)','EXECUTE')
    and not exists(select 1 from unnest(array['public','anon','authenticated']) r
      where has_function_privilege(r,'atum.cloud_signup_eligible(uuid,uuid)'::regprocedure,'EXECUTE')),
  'only service_role executes the eligibility read');
set local role service_role;
select atum.cloud_signup_eligible(current_setting('s.a')::uuid,current_setting('s.a_agent')::uuid) as el_fresh \gset
select atum.cloud_signup_eligible(current_setting('s.a')::uuid,current_setting('s.second')::uuid) as el_created \gset
select atum.cloud_signup_eligible(current_setting('s.b')::uuid,current_setting('s.a_agent')::uuid) as el_foreign \gset
reset role;
select is(:'el_fresh'::jsonb,jsonb_build_object('eligible',true,'assistantId',
    (select id from atum.assistants where principal=current_setting('s.a_agent')::uuid)),
  'a fresh default agent is eligible, and the answer names its assistant (the definition seed needs it)');
-- 0494 (S2 for everyone): later hires share fresh-agent eligibility; only a foreign agent is refused.
select is(:'el_created'::jsonb,jsonb_build_object('eligible',true,'assistantId',
    (select id from atum.assistants where principal=current_setting('s.second')::uuid)),'a fresh hire is eligible (0494)');
select is(:'el_foreign'::jsonb,'{"eligible":false,"reason":"not_agent"}'::jsonb,'another owner''s agent is not');
select throws_ok(format($q$select atum.cloud_signup_eligible(%L,%L)$q$,gen_random_uuid(),current_setting('s.a_agent')),
  'matrix_denied','an unknown owner is refused');
update atum.matrix_agents set answering_mode='cloud' where principal=current_setting('s.b_agent')::uuid;
select is(atum.cloud_signup_eligible(current_setting('s.b')::uuid,current_setting('s.b_agent')::uuid),
  jsonb_build_object('eligible',true,'assistantId',
    (select id from atum.assistants where principal=current_setting('s.b_agent')::uuid)),
  'a fresh cloud default is eligible: answering mode is not runtime history');
update atum.matrix_agents set answering_mode='local' where principal=current_setting('s.b_agent')::uuid;
-- A local executor (a Mac that has been set up) is history.
insert into atum.matrix_executors(id,owner,agent,kind,device,operation_id,state)
  values('24600000-0000-4000-8000-0000000000e1',current_setting('s.b')::uuid,current_setting('s.b_agent')::uuid,
    'local','ATUM_LOCAL_246',gen_random_uuid(),'active');
select is(atum.cloud_signup_eligible(current_setting('s.b')::uuid,current_setting('s.b_agent')::uuid),
  '{"eligible":false,"reason":"has_history"}'::jsonb,'an agent with a local executor (an existing Mac account) is not');
delete from atum.matrix_executors where id='24600000-0000-4000-8000-0000000000e1';

-- Before any enrollment exists there is nothing to bootstrap.
select is(pg_temp.err_detail(format($q$select atum.cloud_signup_begin(%L,%L,1)$q$,
    current_setting('s.a'),current_setting('s.req'))),
  'matrix_denied/cloud_enrollment_required','no enrollment for the request: refused (the Shell enrolls first)');

create temporary table s_enroll on commit drop as select atum.cloud_enrollment_create(
  current_setting('s.a')::uuid,jsonb_build_object('requestId',current_setting('s.req'),'kind','cloud',
    'agentPrincipal',current_setting('s.a_agent'),'ownerDevice','atum-signup','disclosureVersion',1)) r;
select set_config('s.enrollment',(select r->'enrollment'->>'enrollmentId' from s_enroll),true);
select set_config('s.executor',(select r->'enrollment'->>'executorId' from s_enroll),true);
create temporary table s_enroll2 on commit drop as select atum.cloud_enrollment_create(
  current_setting('s.a')::uuid,jsonb_build_object('requestId',current_setting('s.req2'),'kind','cloud',
    'agentPrincipal',current_setting('s.second'),'ownerDevice','atum-signup','disclosureVersion',1)) r;
create temporary table s_enroll_b on commit drop as select atum.cloud_enrollment_create(
  current_setting('s.b')::uuid,jsonb_build_object('requestId',current_setting('s.reqb'),'kind','cloud',
    'agentPrincipal',current_setting('s.b_agent'),'ownerDevice','atum-signup','disclosureVersion',1)) r;

create temporary table s_before on commit drop as
  select (item->>'changeId')::bigint change_id, item ? 'conversationBootstrap' bootstrap
  from jsonb_array_elements(atum.cloud_controller_assignments(
    '24600000-0000-4000-8000-000000000001',repeat('d',64),null)->'assignments') item
  where item->>'executorId'=current_setting('s.executor');
select is(atum.cloud_signup_eligible(current_setting('s.a')::uuid,current_setting('s.a_agent')::uuid),
  '{"eligible":false,"reason":"has_history"}'::jsonb,'once the sign-up enrollment exists the agent has history: a repeat sign-in cannot enroll twice');
select ok((select not bootstrap from s_before),
  'before sign-up begin the controller is not asked to bootstrap a room for the default agent');

-- ── Refusals (all as the Shell's role) ──
set local role service_role;
select pg_temp.err_detail(format($q$select atum.cloud_signup_begin(%L,%L,1,%L)$q$,
    current_setting('s.a'),current_setting('s.req'),current_setting('s.second'))) as non_default \gset
select pg_temp.err_detail(format($q$select atum.cloud_signup_begin(%L,%L,1)$q$,
    current_setting('s.a'),current_setting('s.req2'))) as non_default_request \gset
select pg_temp.err_detail(format($q$select atum.cloud_signup_begin(%L,%L,1,%L)$q$,
    current_setting('s.b'),current_setting('s.reqb'),current_setting('s.a_agent'))) as foreign_agent \gset
select pg_temp.err_detail(format($q$select atum.cloud_signup_begin(%L,%L,1)$q$,
    current_setting('s.b'),current_setting('s.req'))) as foreign_request \gset
select pg_temp.err_detail(format($q$select atum.cloud_signup_begin(%L,%L,3)$q$,
    current_setting('s.a'),current_setting('s.req'))) as unknown_disclosure \gset
select pg_temp.err_detail(format($q$select atum.cloud_signup_begin(%L,%L,0)$q$,
    current_setting('s.a'),current_setting('s.req'))) as bad_disclosure \gset
select pg_temp.err_detail(format($q$select atum.cloud_signup_begin(%L,%L,1)$q$,
    gen_random_uuid(),current_setting('s.req'))) as unknown_owner \gset
reset role;
select is(:'non_default'::text,'matrix_denied/','a created agent passed explicitly is refused (only the default is eligible)');
select is(:'non_default_request'::text,'matrix_denied/cloud_enrollment_required',
  'the request of a created agent''s enrollment never bootstraps: it resolves the default, finds no enrollment of its own');
select is(:'foreign_agent'::text,'matrix_denied/','another owner''s agent is refused');
select is(:'foreign_request'::text,'matrix_denied/cloud_enrollment_required',
  'another owner''s enrollment request is not found for this owner');
select is(:'unknown_disclosure'::text,'matrix_denied/consent_required','an unknown disclosure version is refused');
select is(:'bad_disclosure'::text,'matrix_invalid/','a non-positive disclosure version is invalid');
select is(:'unknown_owner'::text,'matrix_denied/','an unknown owner is refused');
select throws_ok(format($q$select atum.cloud_signup_begin(%L,%L,1)$q$,current_setting('s.a'),null::text),
  'matrix_invalid','a missing request id is invalid');
select is((select count(*) from atum_private.mobile_agent_lifecycle_requests),0::bigint,
  'none of the refusals wrote a lifecycle row');

-- A retired disclosure is refused; a newer active one than the enrollment was made under is refused too.
update atum_private.cloud_disclosures set active=false where kind='cloud';
select is(pg_temp.err_detail(format($q$select atum.cloud_signup_begin(%L,%L,1)$q$,
    current_setting('s.a'),current_setting('s.req'))),
  'matrix_denied/consent_required','an inactive disclosure version is refused');
update atum_private.cloud_disclosures set active=true,version=2 where kind='cloud';
select is(pg_temp.err_detail(format($q$select atum.cloud_signup_begin(%L,%L,2)$q$,
    current_setting('s.a'),current_setting('s.req'))),
  'matrix_denied/consent_required','an active disclosure other than the one the enrollment was made under is refused');
update atum_private.cloud_disclosures set version=1 where kind='cloud';

-- ── The happy path ──
set local role service_role;
select atum.cloud_signup_begin(current_setting('s.a')::uuid,current_setting('s.req')::uuid,1,
  current_setting('s.a_agent')::uuid) as first \gset
select atum.cloud_signup_begin(current_setting('s.a')::uuid,current_setting('s.req')::uuid,1) as replay \gset
reset role;
select is(:'first'::jsonb->>'agentPrincipal',current_setting('s.a_agent'),'it binds the default agent');
select is(:'first'::jsonb->>'enrollmentId',current_setting('s.enrollment'),'and its sign-up enrollment');
select is(:'first'::jsonb->>'assistantId',(select id::text from atum.assistants
    where owner_principal=current_setting('s.a')::uuid and principal=current_setting('s.a_agent')::uuid),
  'and its assistant');
select is(:'first'::jsonb->>'ownerDevice','atum-signup','the owner device is the enrollment''s');
select is(:'replay'::jsonb,:'first'::jsonb,'an exact retry (agent given or not) replays the stored record');
select is((select count(*) from atum_private.mobile_agent_lifecycle_requests
  where owner=current_setting('s.a')::uuid),1::bigint,'one lifecycle row for the default agent, however often it is retried');
select is(atum.mobile_agent_lifecycle_resume(current_setting('s.a')::uuid,current_setting('s.req')::uuid),
  :'first'::jsonb,'0233''s resume reads the same record');

-- The controller is asked to create the room, and the enrollment moved on the feed.
create temporary table s_after on commit drop as
  select (item->>'changeId')::bigint change_id, item->'conversationBootstrap' bootstrap
  from jsonb_array_elements(atum.cloud_controller_assignments(
    '24600000-0000-4000-8000-000000000001',repeat('d',64),null)->'assignments') item
  where item->>'executorId'=current_setting('s.executor');
select ok((select bootstrap='true'::jsonb from s_after),'the assignments feed now asks the controller to bootstrap the default agent''s room');
select ok((select a.change_id>b.change_id from s_after a,s_before b),
  'and the enrollment advanced on the feed, so a controller that already read it sees the change');

-- Another owner's, and the created agent's, assignments are not asked to bootstrap.
select ok(not exists(select 1 from jsonb_array_elements(atum.cloud_controller_assignments(
    '24600000-0000-4000-8000-000000000001',repeat('d',64),null)->'assignments') item
  where item ? 'conversationBootstrap' and item->>'executorId'<>current_setting('s.executor')),
  'no other enrollment is asked to bootstrap');

-- ── 0233's own room binding serves the default agent unchanged ──
select is(atum.cloud_controller_agent_lifecycle_room('24600000-0000-4000-8000-000000000001',
  current_setting('s.executor')::uuid,repeat('d',64),'!signup-a:signup.test')->>'roomId','!signup-a:signup.test',
  'the controller binds the default agent''s room through 0233''s function');
select ok(not exists(select 1 from jsonb_array_elements(atum.cloud_controller_assignments(
    '24600000-0000-4000-8000-000000000001',repeat('d',64),null)->'assignments') item
  where item->>'executorId'=current_setting('s.executor') and item ? 'conversationBootstrap'),
  'once bound, the bootstrap intent is cleared');
create temporary table s_bound on commit drop as
  select (item->>'changeId')::bigint change_id
  from jsonb_array_elements(atum.cloud_controller_assignments(
    '24600000-0000-4000-8000-000000000001',repeat('d',64),null)->'assignments') item
  where item->>'executorId'=current_setting('s.executor');
set local role service_role;
select atum.cloud_signup_begin(current_setting('s.a')::uuid,current_setting('s.req')::uuid,1) as late_replay \gset
reset role;
select is(:'late_replay'::jsonb,:'first'::jsonb,'a retry after the room is bound still replays the same record');
select ok((select change_id from s_bound)=(select (item->>'changeId')::bigint
  from jsonb_array_elements(atum.cloud_controller_assignments('24600000-0000-4000-8000-000000000001',repeat('d',64),null)->'assignments') item
  where item->>'executorId'=current_setting('s.executor')),
  'and writes nothing: the replay never re-opens the bootstrap');
select is((select value->>'state' from (select atum.mobile_agent_lifecycle_snapshot(current_setting('s.a')::uuid,
    current_setting('s.req')::uuid) value) s),'starting',
  '0233''s snapshot reads the default agent as starting (room bound, enrollment not yet trusted)');

-- ── Conflict, revoked enrollment, anon/authenticated ──
update atum_private.cloud_enrollments set owner_device='someone-else' where id=current_setting('s.enrollment')::uuid;
select is(pg_temp.err(format($q$select atum.cloud_signup_begin(%L,%L,1)$q$,current_setting('s.a'),current_setting('s.req'))),
  'PT409/matrix_conflict/','different bytes under the same request are a conflict');
update atum_private.cloud_enrollments set owner_device='atum-signup' where id=current_setting('s.enrollment')::uuid;

update atum_private.cloud_enrollments set state='revoked' where owner=current_setting('s.b')::uuid;
select is(pg_temp.err_detail(format($q$select atum.cloud_signup_begin(%L,%L,1)$q$,current_setting('s.b'),current_setting('s.reqb'))),
  'matrix_denied/cloud_enrollment_required','a revoked enrollment is not bootstrapped');

set local role anon;
select is(left(pg_temp.err(format($q$select atum.cloud_signup_begin(%L,%L,1)$q$,current_setting('s.a'),current_setting('s.req'))),5),
  '42501','anon cannot execute it');
reset role;
set local role authenticated;
select is(left(pg_temp.err(format($q$select atum.cloud_signup_begin(%L,%L,1)$q$,current_setting('s.a'),current_setting('s.req'))),5),
  '42501','authenticated cannot execute it');
reset role;

-- A default is never retired (a CHECK), so an inactive default is one whose agent principal is suspended.
update atum_private.cloud_enrollments set state='provisioning' where owner=current_setting('s.b')::uuid;
update atum.principals set state='suspended' where id=current_setting('s.b_agent')::uuid;
select is(pg_temp.err_detail(format($q$select atum.cloud_signup_begin(%L,%L,1)$q$,current_setting('s.b'),current_setting('s.reqb'))),
  'matrix_denied/','a default whose agent is suspended is refused');
update atum.principals set state='suspended' where id=current_setting('s.a')::uuid;
select is(pg_temp.err_detail(format($q$select atum.cloud_signup_begin(%L,%L,1)$q$,current_setting('s.a'),current_setting('s.req'))),
  'matrix_denied/','a suspended owner is refused');

select * from finish();
rollback;
