begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();

select ok(has_function_privilege('service_role','atum.company_ai_session_retain(uuid,text,uuid,jsonb)','execute')
  and has_function_privilege('service_role','atum.company_ai_session_rotate_begin(uuid,text,uuid,jsonb)','execute')
  and not has_function_privilege('authenticated','atum.company_ai_session_rotate_begin(uuid,text,uuid,jsonb)','execute')
  and has_function_privilege('service_role','atum.company_channel_manager_session_retain(uuid,text,uuid,jsonb)','execute')
  and has_function_privilege('service_role','atum.company_project_reader_session_retain(uuid,text,uuid,jsonb)','execute'),
  'the Shell service role receives the three retain RPCs');
select ok(not has_function_privilege('authenticated','atum.company_ai_session_retain(uuid,text,uuid,jsonb)','execute')
  and not has_function_privilege('anon','atum.company_channel_manager_session_retain(uuid,text,uuid,jsonb)','execute')
  and not has_function_privilege('service_role','atum_private.session_retain_input(jsonb)','execute'),
  'ordinary API roles and private helpers gain no retain capability');

-- ---------------------------------------------------------------------------
-- Company AI: a real 0321 identity with a committed live session.
-- ---------------------------------------------------------------------------
select set_config('r391.issuer','https://rotation-keep.invalid/'||gen_random_uuid(),true);
select set_config('r391.owner_subject','owner'||replace(gen_random_uuid()::text,'-',''),true);
select set_config('r391.owner',atum.matrix_resolve_principal(
  current_setting('r391.issuer'),current_setting('r391.owner_subject'))->>'principal',true);
select set_config('r391.tmp',atum.matrix_human_user_record(current_setting('r391.owner')::uuid,
  current_setting('r391.issuer'),current_setting('r391.owner_subject'),'@rotation-owner:matrix.invalid')::text,true);
select set_config('r391.company',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('r391.company')::uuid,'organization');
insert into atum_private.company_workspaces(principal,issuer,display_name,created_by,owner)
  values(current_setting('r391.company')::uuid,current_setting('r391.issuer'),'Rotation TAP',
    current_setting('r391.owner')::uuid,current_setting('r391.owner')::uuid);
insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at,admission_epoch)
  values(current_setting('r391.company')::uuid,current_setting('r391.owner')::uuid,'admin','active',
    current_setting('r391.owner')::uuid,clock_timestamp(),1);
select set_config('r391.controller',gen_random_uuid()::text,true);
insert into atum_private.cloud_controllers(id) values(current_setting('r391.controller')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
  values(current_setting('r391.controller')::uuid,repeat('9',64));
select set_config('r391.work',atum.company_ai_assignment_work(
  current_setting('r391.controller')::uuid,repeat('9',64),null)::text,true);
select set_config('r391.agent',current_setting('r391.work')::jsonb#>>'{_identityWork,0,agentPrincipal}',true);
select set_config('r391.executor',current_setting('r391.work')::jsonb#>>'{_identityWork,0,executorId}',true);
select set_config('r391.tmp',atum.company_ai_identity_bound(
  current_setting('r391.controller')::uuid,repeat('9',64),current_setting('r391.company')::uuid,
  current_setting('r391.agent')::uuid,current_setting('r391.executor')::uuid,current_setting('r391.issuer'),
  'ROTATIONMAS','@rotation-cos:matrix.invalid')::text,true);

create function pg_temp.ai(resource text, input jsonb) returns jsonb language sql as $$
  select atum.company_ai_controller(current_setting('r391.controller')::uuid,repeat('9',64),
    current_setting('r391.executor')::uuid,resource,input)
$$;
create function pg_temp.ai_retain(operation text, session text, stale boolean, digest text default repeat('9',64))
returns jsonb language sql as $$
  select atum.company_ai_session_retain(current_setting('r391.controller')::uuid,digest,
    current_setting('r391.executor')::uuid,jsonb_build_object('schemaVersion',1,'operationId',operation,
      'sessionId',session,'stale',stale))
$$;
create function pg_temp.ai_term() returns jsonb language sql as $$
  select jsonb_build_object('assignmentEpoch',current_setting('r391.epoch')::bigint,'homeEpoch',1,'storeGeneration',1,
    'holderId',current_setting('r391.holder')::uuid,'leaseToken',current_setting('r391.lease')::jsonb->>'leaseToken')
$$;
create function pg_temp.ai_rotate() returns jsonb language sql as $$
  select atum.company_ai_session_rotate_begin(current_setting('r391.controller')::uuid,repeat('9',64),
    current_setting('r391.executor')::uuid,pg_temp.ai_term()||jsonb_build_object('schemaVersion',1,'operation','rotate'))
$$;
create function pg_temp.ai_commit(operation text, expires interval) returns jsonb language sql as $$
  select pg_temp.ai('session_commit',pg_temp.ai_term()||jsonb_build_object('operationId',operation,
    'sessionId','ROTATIONLIVE','expiresAt',(clock_timestamp()+expires)::text))
$$;
create function pg_temp.ai_lease() returns text language sql as $$
  select set_config('r391.lease',pg_temp.ai('lease',jsonb_build_object('schemaVersion',1,'operation','acquire',
    'assignmentEpoch',current_setting('r391.epoch')::bigint,'homeEpoch',1,
    'holderId',current_setting('r391.holder')::uuid))::text,true)
$$;
create function pg_temp.ai_begin(operation text) returns jsonb language sql as $$
  select pg_temp.ai('session_begin',pg_temp.ai_term()||jsonb_build_object('schemaVersion',1,'operation',operation))
$$;

select set_config('r391.holder',gen_random_uuid()::text,true);
select set_config('r391.epoch','1',true);
select pg_temp.ai_lease() is not null;
select is(current_setting('r391.lease')::jsonb->>'state','held','the Company AI runtime holds the lease');
select set_config('r391.create',pg_temp.ai_begin('create')::text,true);
select set_config('r391.expires',(clock_timestamp()+interval '50 minutes')::text,true);
select is(pg_temp.ai('session_commit',pg_temp.ai_term()||jsonb_build_object(
  'operationId',current_setting('r391.create')::jsonb->>'operationId','sessionId','ROTATIONLIVE',
  'expiresAt',current_setting('r391.expires')))->>'committed','true','the live session is committed');
select is(pg_temp.ai('custody',pg_temp.ai_term()||jsonb_build_object('schemaVersion',1,'operation','put',
  'expectedGeneration',0,'sealedCiphertext','rotation-custody'))->>'state','published',
  'custody publishes, so the Chief of Staff is ready before rotation');
select is((select atum_private.company_ai_current_state(a) from atum_private.company_ai_agents a
  where a.company=current_setting('r391.company')::uuid),'ready','precondition: computed ready');

-- Routine rotation begins (0391 rotate-begin), the provider outcome is unknown, the Shell retains.
select set_config('r391.rotate',pg_temp.ai_rotate()::text,true);
select is(current_setting('r391.rotate')::jsonb->>'providerAllowed','true','routine rotation is admitted');
select is((select state from atum.matrix_executors where id=current_setting('r391.executor')::uuid),'rotating',
  'precondition: the executor is rotating');
select throws_ok(format('select pg_temp.ai_retain(%L,%L,false,%L)',current_setting('r391.rotate')::jsonb->>'operationId',
  'ROTATIONLIVE',repeat('0',64)),'P0001','matrix_denied','retain requires the current controller credential');
select throws_ok(format('select pg_temp.ai_retain(%L,%L,false)',current_setting('r391.rotate')::jsonb->>'operationId',
  'ROTATIONOTHER'),'P0001','matrix_denied','retain names exactly the live session it keeps');
select throws_ok(format('select pg_temp.ai_retain(%L,%L,false)',current_setting('r391.create')::jsonb->>'operationId',
  'ROTATIONLIVE'),'P0001','matrix_denied','a create operation can never be retained');
select is(pg_temp.ai_retain(current_setting('r391.rotate')::jsonb->>'operationId','ROTATIONLIVE',false)->>'retained',
  'true','an unknown-outcome rotation is retained');
select is((select state||'/'||session_id||'/'||(expires_at=current_setting('r391.expires')::timestamptz)::text
  from atum.matrix_executors where id=current_setting('r391.executor')::uuid),'active/ROTATIONLIVE/true',
  'the executor keeps the same live session and expiry');
select is((select state||'/'||session_id from atum_private.company_ai_session_operations
  where operation=(current_setting('r391.rotate')::jsonb->>'operationId')::uuid),'retained/ROTATIONLIVE',
  'the operation is closed as retained and names the kept session');
select is((select a.state||'/'||atum_private.company_ai_current_state(a)||'/'||e.state||'/'||e.trust
  from atum_private.company_ai_agents a join atum_private.cloud_enrollments e on e.executor=a.executor
  where a.company=current_setting('r391.company')::uuid),'ready/ready/active/trusted',
  'no attention or recovery_needed transition: the Chief of Staff stays ready');
select is((select count(*)::text from atum_private.company_ai_leases
  where executor=current_setting('r391.executor')::uuid),'1','the held lease is untouched');
select ok(not exists(select 1 from atum_private.company_ai_session_operations
  where executor=current_setting('r391.executor')::uuid and state in ('pending','uncertain')),
  '0388 sees no unresolved session operation');
select is(pg_temp.ai_retain(current_setting('r391.rotate')::jsonb->>'operationId','ROTATIONLIVE',false)->>'retained',
  'true','an exact retain replays');
select throws_ok(format('select pg_temp.ai(%L,%L)','session_commit',(pg_temp.ai_term()||jsonb_build_object(
  'operationId',current_setting('r391.rotate')::jsonb->>'operationId','sessionId','ROTATIONLIVE',
  'expiresAt',(clock_timestamp()+interval '55 minutes')::text))::text),
  'P0001','matrix_denied','a late commit of a retained rotation is refused');
select throws_ok(format('select pg_temp.ai(%L,%L)','session_abandon',jsonb_build_object(
  'operationId',current_setting('r391.rotate')::jsonb->>'operationId','sessionId','ROTATIONLIVE','expiresAt',null)::text),
  'P0001','matrix_denied','a retained rotation can no longer be escalated to revocation');
select throws_ok($$insert into atum_private.company_ai_session_operations(executor,action,assignment_epoch,home_epoch,
    store_generation,state,session_id)
  values(current_setting('r391.executor')::uuid,'create',1,1,1,'retained','ROTATIONLIVE')$$,
  '23514',null,'only a rotate that names its session can be retained');

-- The next cycle rotates the kept session normally.
select set_config('r391.next',pg_temp.ai_rotate()::text,true);
select is(current_setting('r391.next')::jsonb->>'providerAllowed','true','the next cycle may rotate again');
select is(pg_temp.ai_commit(current_setting('r391.next')::jsonb->>'operationId',interval '59 minutes')->>'committed',
  'true','and commits the same session with a fresh expiry');
select is((select a.state||'/'||atum_private.company_ai_current_state(a)||'/'||e.state||'/'||e.trust
  from atum_private.company_ai_agents a join atum_private.cloud_enrollments e on e.executor=a.executor
  where a.company=current_setting('r391.company')::uuid),'ready/ready/active/trusted',
  '0398 keeps the stored Chief of Staff ready after a healthy rotation commit');

-- If any readiness condition is gone, a rotation commit must return the stored
-- row to preparing rather than preserving stale readiness.
select set_config('r391.not_ready',pg_temp.ai_rotate()::text,true);
delete from atum_private.company_ai_custody where executor=current_setting('r391.executor')::uuid;
select is(pg_temp.ai_commit(current_setting('r391.not_ready')::jsonb->>'operationId',interval '59 minutes')->>'committed',
  'true','a rotation still commits after current custody is removed');
select is((select a.state||'/'||atum_private.company_ai_current_state(a)
  from atum_private.company_ai_agents a where a.company=current_setting('r391.company')::uuid),
  'preparing/preparing','0398 demotes the stored state when rotation readiness no longer holds');

-- A rotate a live request may still own is replayed, never driven twice.
select set_config('r391.dead',pg_temp.ai_rotate()::text,true);
select is(pg_temp.ai_rotate()->>'providerAllowed','false','a fresh pending rotation is not taken over');

-- Review r1/r2: request A begins a rotate at epoch 1, the owner turns the CoS
-- Off and On (epoch 3), and request B arrives at epoch 3. 0321 session_begin
-- answers the superseded pending operation with a conflict forever. B must not
-- take it over while A may still be alive: A's delayed regenerate would revoke
-- the token B delivered. B waits out the 6-minute age fence, then takes over.
select set_config('r391.off',atum.company_ai_configure(current_setting('r391.owner')::uuid,
  current_setting('r391.company')::uuid,jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),
  'expectedRevision',1,'enabled',false))::text,true);
select set_config('r391.on',atum.company_ai_configure(current_setting('r391.owner')::uuid,
  current_setting('r391.company')::uuid,jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),
  'expectedRevision',2,'enabled',true))::text,true);
select set_config('r391.old_lease',current_setting('r391.lease'),true);
select set_config('r391.epoch',(select assignment_epoch::text from atum_private.company_ai_agents
  where company=current_setting('r391.company')::uuid),true);
select is(current_setting('r391.epoch'),'3','Off/On advanced the assignment epoch twice');
select pg_temp.ai_lease() is not null;
select is(current_setting('r391.lease')::jsonb->>'state','held','B re-takes the lease at the new epoch');
select throws_ok($$select pg_temp.ai_begin('rotate')$$,'PT409','matrix_request_conflict',
  '0321 session_begin cannot get past the superseded pending rotate (the stuck state)');
select is(pg_temp.ai_rotate()->>'providerAllowed','false',
  'B is refused while A, at the old epoch, may still be in flight');
select is((select state from atum_private.company_ai_session_operations
  where operation=(current_setting('r391.dead')::jsonb->>'operationId')::uuid),'pending',
  'A''s operation is not taken over early');
select throws_ok(format('select pg_temp.ai(%L,%L)','session_commit',(jsonb_build_object('assignmentEpoch',1,
  'homeEpoch',1,'storeGeneration',1,'holderId',current_setting('r391.holder')::uuid,
  'leaseToken',current_setting('r391.old_lease')::jsonb->>'leaseToken',
  'operationId',current_setting('r391.dead')::jsonb->>'operationId','sessionId','ROTATIONLIVE',
  'expiresAt',(clock_timestamp()+interval '59 minutes')::text))::text),
  'P0001','matrix_denied','A''s delayed commit at the old epoch is refused');
update atum_private.company_ai_session_operations set created_at=clock_timestamp()-interval '7 minutes'
  where operation=(current_setting('r391.dead')::jsonb->>'operationId')::uuid;
select set_config('r391.after_onoff',pg_temp.ai_rotate()::text,true);
select is(current_setting('r391.after_onoff')::jsonb->>'providerAllowed','true',
  'once A is older than any request can live, B retains it and rotates at the new epoch');
select is((select state||'/'||session_id from atum_private.company_ai_session_operations
  where operation=(current_setting('r391.dead')::jsonb->>'operationId')::uuid),'retained/ROTATIONLIVE',
  'A''s operation is closed as retained, naming the kept session');
select is(pg_temp.ai_commit(current_setting('r391.after_onoff')::jsonb->>'operationId',interval '59 minutes')
  ->>'committed','true','the same session commits at the new epoch');

-- P1 (review): a rotate that died with 2 minutes left, found 11 minutes later
-- after the recorded expiry. 0321 refuses an expired rotate and 0388 needs a
-- revoked session, so only a same-session regenerate can recover it.
update atum.matrix_executors set expires_at=clock_timestamp()+interval '2 minutes'
  where id=current_setting('r391.executor')::uuid;
select set_config('r391.late',pg_temp.ai_rotate()::text,true);
select is(current_setting('r391.late')::jsonb->>'providerAllowed','true','a rotate begins with 2 minutes left');
update atum_private.company_ai_session_operations set created_at=clock_timestamp()-interval '11 minutes'
  where operation=(current_setting('r391.late')::jsonb->>'operationId')::uuid;
update atum.matrix_executors set expires_at=clock_timestamp()-interval '9 minutes'
  where id=current_setting('r391.executor')::uuid;
select is(pg_temp.ai_retain(current_setting('r391.late')::jsonb->>'operationId','ROTATIONLIVE',true)->>'retained',
  'true','stale retain closes the dead operation (the session is now past its recorded expiry)');
select throws_ok($$select pg_temp.ai_begin('rotate')$$,'P0001','matrix_denied',
  '0321 session_begin refuses a rotate after the recorded expiry (the bug)');
select set_config('r391.renew',pg_temp.ai_rotate()::text,true);
select is(current_setting('r391.renew')::jsonb->>'providerAllowed','true',
  'rotate-begin admits a same-session regenerate after the recorded expiry');
select is(pg_temp.ai_commit(current_setting('r391.renew')::jsonb->>'operationId',interval '59 minutes')
  ->>'committed','true','the regenerated session commits a fresh expiry');
select is((select state||'/'||session_id||'/'||(expires_at>clock_timestamp()+interval '58 minutes')::text
  from atum.matrix_executors where id=current_setting('r391.executor')::uuid),'active/ROTATIONLIVE/true',
  'the Chief of Staff is live again on the same session');

-- The same 11-minutes-dead rotate, with no Shell retain in between: rotate-begin
-- itself takes it over and renews.
select set_config('r391.dead2',pg_temp.ai_rotate()::text,true);
update atum_private.company_ai_session_operations set created_at=clock_timestamp()-interval '11 minutes'
  where operation=(current_setting('r391.dead2')::jsonb->>'operationId')::uuid;
update atum.matrix_executors set expires_at=clock_timestamp()-interval '9 minutes'
  where id=current_setting('r391.executor')::uuid;
select is(pg_temp.ai_rotate()->>'providerAllowed','true','rotate-begin takes over a stale operation and renews');
select is((select state from atum_private.company_ai_session_operations
  where operation=(current_setting('r391.dead2')::jsonb->>'operationId')::uuid),'retained',
  'the taken-over operation is retained, never revoked');
select ok((select a.state<>'attention' and e.trust<>'recovery_needed' and e.state not in ('revoking','revoked')
    and x.state not in ('revoking','revoked')
  from atum_private.company_ai_agents a join atum_private.cloud_enrollments e on e.executor=a.executor
  join atum.matrix_executors x on x.id=a.executor where a.company=current_setting('r391.company')::uuid),
  'no attention, revoking or recovery_needed through Off/On, expiry or takeover');
select throws_ok(format('select atum.company_ai_session_rotate_begin(%L,%L,%L,%L)',current_setting('r391.controller'),
  repeat('0',64),current_setting('r391.executor'),(pg_temp.ai_term()||'{"schemaVersion":1,"operation":"rotate"}')::text),
  'P0001','matrix_denied','rotate-begin requires the current controller credential');
select throws_ok(format('select atum.company_ai_session_rotate_begin(%L,%L,%L,%L)',current_setting('r391.controller'),
  repeat('9',64),current_setting('r391.executor'),(pg_temp.ai_term()||'{"schemaVersion":1,"operation":"create"}')::text),
  'P0001','matrix_invalid','rotate-begin never begins a create');

-- ---------------------------------------------------------------------------
-- Shared channel-room manager (0197): the identity every company's admissions use.
-- ---------------------------------------------------------------------------
select set_config('r391.manager',atum.company_channel_manager_assign(current_setting('r391.controller')::uuid,
  repeat('9',64),current_setting('r391.issuer'),'ROTATIONMANAGER','@rotation-manager:matrix.invalid')::text,true);
select set_config('r391.m_exec',current_setting('r391.manager')::jsonb->>'executorId',true);
select set_config('r391.m_holder',gen_random_uuid()::text,true);
create function pg_temp.mgr(input jsonb) returns jsonb language sql as $$
  select atum.company_channel_manager_controller(current_setting('r391.controller')::uuid,repeat('9',64),
    current_setting('r391.m_exec')::uuid,input)
$$;
create function pg_temp.mgr_term() returns jsonb language sql as $$
  select jsonb_build_object('holderId',current_setting('r391.m_holder')::uuid,
    'leaseToken',current_setting('r391.m_lease')::jsonb->>'leaseToken','assignmentEpoch',1,'storeGeneration',1)
$$;
create function pg_temp.mgr_retain(operation text, session text, stale boolean) returns jsonb language sql as $$
  select atum.company_channel_manager_session_retain(current_setting('r391.controller')::uuid,repeat('9',64),
    current_setting('r391.m_exec')::uuid,jsonb_build_object('schemaVersion',1,'operationId',operation,
      'sessionId',session,'stale',stale))
$$;
select set_config('r391.m_lease',pg_temp.mgr(jsonb_build_object('operation','lease-acquire',
  'holderId',current_setting('r391.m_holder')::uuid,'assignmentEpoch',1))::text,true);
select set_config('r391.m_create',pg_temp.mgr(pg_temp.mgr_term()||jsonb_build_object(
  'operation','session-begin','action','create'))::text,true);
select set_config('r391.m_expires',(clock_timestamp()+interval '50 minutes')::text,true);
select lives_ok(format('select pg_temp.mgr(%L)',(pg_temp.mgr_term()||jsonb_build_object('operation','session-commit',
  'operationId',current_setting('r391.m_create')::jsonb->>'sessionOperationId','sessionId','MANAGERLIVE',
  'expiresAt',current_setting('r391.m_expires')))::text),'the manager session is committed');
select is((select session_operation_at is null from atum_private.company_channel_manager),true,
  'a committed operation leaves no begin stamp');
select set_config('r391.m_rotate',pg_temp.mgr(pg_temp.mgr_term()||jsonb_build_object(
  'operation','session-begin','action','rotate'))::text,true);
select is((select session_state||'/'||(session_operation_at is not null)::text
  from atum_private.company_channel_manager),'rotating/true','a begun rotation is stamped');
select throws_ok(format('select pg_temp.mgr_retain(%L,%L,false)',
  current_setting('r391.m_rotate')::jsonb->>'sessionOperationId','MANAGEROTHER'),
  'P0001','matrix_denied','manager retain names exactly the live session');
select is(pg_temp.mgr_retain(current_setting('r391.m_rotate')::jsonb->>'sessionOperationId','MANAGERLIVE',false)
  ->>'retained','true','an unknown-outcome manager rotation is retained');
select is((select session_state||'/'||session_id||'/'||trust||'/'||(session_operation is null)::text||'/'
    ||(session_expires=current_setting('r391.m_expires')::timestamptz)::text||'/'||(lease_holder is not null)::text
  from atum_private.company_channel_manager),'active/MANAGERLIVE/pending/true/true/true',
  'the manager keeps its live session, trust, expiry and lease: no revoking or recovery_needed');
select throws_ok(format('select pg_temp.mgr(%L)',jsonb_build_object('operation','session-abandon',
  'operationId',current_setting('r391.m_rotate')::jsonb->>'sessionOperationId','sessionId','MANAGERLIVE',
  'expiresAt',null)::text),'P0001','matrix_denied','a retained manager rotation cannot be escalated to revocation');
select set_config('r391.m_dead',pg_temp.mgr(pg_temp.mgr_term()||jsonb_build_object(
  'operation','session-begin','action','rotate'))::text,true);
select is(pg_temp.mgr_retain(current_setting('r391.m_dead')::jsonb->>'sessionOperationId','MANAGERLIVE',true)
  ->>'retained','false','manager stale takeover refuses a fresh operation');
update atum_private.company_channel_manager set session_operation_at=null;
select is(pg_temp.mgr_retain(current_setting('r391.m_dead')::jsonb->>'sessionOperationId','MANAGERLIVE',true)
  ->>'retained','false','an operation with no recorded begin time is never treated as stale (fail closed)');
update atum_private.company_channel_manager set session_operation_at=clock_timestamp()-interval '11 minutes';
select is(pg_temp.mgr_retain(current_setting('r391.m_dead')::jsonb->>'sessionOperationId','MANAGERLIVE',true)
  ->>'retained','true','manager stale takeover closes an abandoned operation');
select is(pg_temp.mgr(pg_temp.mgr_term()||jsonb_build_object('operation','session-begin','action','rotate'))
  ->>'providerAllowed','true','and the manager can rotate on the next cycle');

-- ---------------------------------------------------------------------------
-- Project reader (0231). The reader row is seeded on a real company project
-- (assignment would also need the source/room graph); its lease, session create,
-- commit and rotate are then driven through the real 0231 controller.
-- ---------------------------------------------------------------------------
select set_config('r391.project',gen_random_uuid()::text,true);
insert into atum_private.company_projects(id,company,display_name,created_by)
  values(current_setting('r391.project')::uuid,current_setting('r391.company')::uuid,'Rotation project',
    current_setting('r391.owner')::uuid);
insert into atum_private.company_project_source_sets(company,project)
  values(current_setting('r391.company')::uuid,current_setting('r391.project')::uuid) on conflict do nothing;
select set_config('r391.reader_principal',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('r391.reader_principal')::uuid,'agent');
insert into atum_private.company_project_readers(company,project,principal,controller,issuer,mas_user,matrix_user)
  values(current_setting('r391.company')::uuid,current_setting('r391.project')::uuid,
    current_setting('r391.reader_principal')::uuid,current_setting('r391.controller')::uuid,
    current_setting('r391.issuer'),'ROTATIONREADER','@rotation-reader:matrix.invalid');
select set_config('r391.r_exec',(select executor::text from atum_private.company_project_readers
  where principal=current_setting('r391.reader_principal')::uuid),true);
select set_config('r391.r_holder',gen_random_uuid()::text,true);
create function pg_temp.rdr(input jsonb) returns jsonb language sql as $$
  select atum.company_project_reader_controller(current_setting('r391.controller')::uuid,repeat('9',64),
    current_setting('r391.r_exec')::uuid,input)
$$;
create function pg_temp.rdr_term() returns jsonb language sql as $$
  select jsonb_build_object('holderId',current_setting('r391.r_holder')::uuid,
    'leaseToken',current_setting('r391.r_lease')::jsonb->>'leaseToken','assignmentEpoch',1)
$$;
select set_config('r391.r_lease',pg_temp.rdr(jsonb_build_object('operation','lease-acquire',
  'holderId',current_setting('r391.r_holder')::uuid,'assignmentEpoch',1))::text,true);
select is(current_setting('r391.r_lease')::jsonb->>'held','true','the reader runtime holds its lease');
select set_config('r391.r_create',pg_temp.rdr(pg_temp.rdr_term()||jsonb_build_object(
  'operation','session-begin','action','create','storeGeneration',1))::text,true);
select lives_ok(format('select pg_temp.rdr(%L)',(pg_temp.rdr_term()||jsonb_build_object('operation','session-commit',
  'operationId',current_setting('r391.r_create')::jsonb->>'sessionOperationId','sessionId','READERLIVE',
  'expiresAt',(clock_timestamp()+interval '50 minutes')::text,'storeGeneration',1))::text),
  'the reader session is committed through 0231');
select set_config('r391.r_rotate',pg_temp.rdr(pg_temp.rdr_term()||jsonb_build_object(
  'operation','session-begin','action','rotate','storeGeneration',1))::text,true);
select is(current_setting('r391.r_rotate')::jsonb->>'providerAllowed','true','a reader rotation begins through 0231');
select set_config('r391.r_op',current_setting('r391.r_rotate')::jsonb->>'sessionOperationId',true);
create function pg_temp.rdr_retain(operation text, session text, stale boolean) returns jsonb language sql as $$
  select atum.company_project_reader_session_retain(current_setting('r391.controller')::uuid,repeat('9',64),
    current_setting('r391.r_exec')::uuid,jsonb_build_object('schemaVersion',1,'operationId',operation,
      'sessionId',session,'stale',stale))
$$;
select is((select session_operation_at is not null from atum_private.company_project_readers
  where executor=current_setting('r391.r_exec')::uuid),true,'a begun reader rotation is stamped');
select is(pg_temp.rdr_retain(current_setting('r391.r_op'),'READERLIVE',true)->>'retained','false',
  'reader stale takeover refuses a fresh operation');
select is(pg_temp.rdr_retain(current_setting('r391.r_op'),'READERLIVE',false)->>'retained','true',
  'an unknown-outcome reader rotation is retained');
select is((select session_state||'/'||session_id||'/'||trust||'/'||(session_operation is null)::text
    ||'/'||(session_operation_at is null)::text
  from atum_private.company_project_readers where executor=current_setting('r391.r_exec')::uuid),
  'active/READERLIVE/pending/true/true','the reader keeps its live session with no recovery_needed');
select throws_ok(format('select pg_temp.rdr_retain(%L,%L,false)',current_setting('r391.r_op'),'READERLIVE'),
  'P0001','matrix_denied','a reader operation is retained at most once');

select * from finish();
rollback;
