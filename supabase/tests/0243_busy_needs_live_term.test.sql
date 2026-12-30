begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(61);
-- Keep the exact revision-zero predecessor fixture this migration tests; 0361
-- separately proves the later saved-policy-by-default invariant.
do $$ begin
  if exists(select 1 from pg_trigger where tgname='matrix_execution_policy_default_assistant') then
    alter table atum.assistants disable trigger matrix_execution_policy_default_assistant;
    alter table atum.matrix_agents disable trigger matrix_execution_policy_default_agent;
    alter table atum_private.device_services disable trigger matrix_execution_policy_default_device;
    alter table atum.matrix_executors disable trigger matrix_execution_policy_default_executor;
  end if;
end $$;
\ir ../../scripts/cloud-file-test-fixture.sql
-- 0243: an invocation makes its executor busy only while that executor holds a live term (R8 c2/c3).
-- The fixture's agent answers in the cloud.  Its cloud executor holds the term `fl` and a dispatched turn `f.invocation` runs under
-- that term.  Sections: A the cloud executor (the c2 restart and the c3 lost lease), B the Mac sibling arm, C a destination that is
-- not the holder (and the answered-unpublished shape, live and dead term), D the same paths called the way production calls them (as
-- service_role).

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text; v_detail text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text,v_detail=pg_exception_detail;
  return v_state||':'||v_msg||coalesce(':'||nullif(v_detail,''),'');
end $$;
create function pg_temp.term() returns uuid language sql as $$
  select token from atum_private.matrix_executor_leases where agent=current_setting('f.agent')::uuid
$$;
create function pg_temp.cloud_acquire(p_token text default null) returns jsonb language sql as $$
  select atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',jsonb_strip_nulls(jsonb_build_object(
    'operation','acquire','executorId',current_setting('f.executor'),'protocol',3,'leaseToken',p_token,
    'readiness',jsonb_build_object('runtimeRevision','64d4840438','capabilities','["browser","files","models","shell"]'::jsonb,'definitionRevision',7))))
$$;
create function pg_temp.cloud_release() returns jsonb language sql as $$
  select atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',jsonb_build_object(
    'operation','release','executorId',current_setting('f.executor'),'protocol',3,'leaseToken',pg_temp.term()))
$$;
create function pg_temp.local_acquire(p_executor uuid,p_token text default null) returns jsonb language sql as $$
  select atum.matrix_executor_lease(current_setting('f.owner')::uuid,jsonb_strip_nulls(jsonb_build_object(
    'operation','acquire','executorId',p_executor,'protocol',2,'leaseToken',p_token)))
$$;
create function pg_temp.status() returns jsonb language sql as $$
  select atum.matrix_execution_status(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid)
$$;
create function pg_temp.policy_next(p_request uuid,p_order jsonb,p_disabled jsonb) returns jsonb language sql as $$
  select atum.matrix_execution_policy_write(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
    jsonb_build_object('requestId',p_request,
      'expectedRevision',coalesce((select revision from atum_private.matrix_execution_policies where agent=current_setting('f.agent')::uuid),0),
      'order',p_order,'disabled',p_disabled))
$$;
-- Did the answer ask the holder to yield?  A Mac's answer carries no selection block unless the gate yields.
create function pg_temp.yields(p_answer jsonb) returns boolean language sql as $$
  select coalesce((p_answer->'selection'->>'yield')::boolean,false)
$$;
create function pg_temp.activity(p_destination text) returns text language sql as $$
  select i.activity from atum_private.matrix_execution_inventory(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid) i
  where i.destination=p_destination
$$;
create function pg_temp.desired() returns text language sql as $$
  select d.destination from atum_private.matrix_execution_desired(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid) d
$$;
create function pg_temp.reset_state() returns void language sql as $$
  delete from atum_private.matrix_executor_leases where agent=current_setting('f.agent')::uuid;
  delete from atum_private.cloud_file_lease_attestations where agent=current_setting('f.agent')::uuid;
  delete from atum_private.matrix_lease_attempts where agent=current_setting('f.agent')::uuid;
  delete from atum_private.matrix_watchdog_holds where agent=current_setting('f.agent')::uuid;
$$;
-- An unexpired, not completed invocation of an executor, stamped with the given term (null: never stamped).
create function pg_temp.in_flight(p_executor uuid,p_event text,p_state text,p_token uuid) returns uuid language sql as $$
  insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,fence,state,expires_at,lease_token)
    select '!busy:test',p_event,current_setting('f.agent')::uuid,current_setting('f.owner')::uuid,p_executor,repeat('9',64),
      'OWNER',x.device,gen_random_uuid(),p_state,clock_timestamp()+interval '20 minutes',p_token
    from atum.matrix_executors x where x.id=p_executor
  returning fence
$$;

-- ── Two Macs: A ranked ahead of the cloud, B behind it (section A's policy; section B ranks them A, B, cloud) ──
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
    identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
    matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state,created_at)
select id,current_setting('f.owner')::uuid,label,'26.6.2',identity_key,atum_private.key_id(identity_key),
  approval_key,atum_private.key_id(approval_key),'@owner:authority.test',matrix_device,
  'aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,array['terminal'],array['test-controller'],'active',created_at
from (values
  ('22222222-2222-4222-8222-222222222222'::uuid,'Mac A','MAC-A',decode(repeat('11',91),'hex'),decode(repeat('12',91),'hex'),'2026-10-13T00:00:00Z'::timestamptz),
  ('33333333-3333-4333-8333-333333333333'::uuid,'Mac B','MAC-B',decode(repeat('21',91),'hex'),decode(repeat('22',91),'hex'),'2026-10-13T00:01:00Z'::timestamptz)
) d(id,label,matrix_device,identity_key,approval_key,created_at);
select is((pg_temp.policy_next('24300000-0000-4000-8000-000000000001',
    '["mac:22222222-2222-4222-8222-222222222222","cloud","mac:33333333-3333-4333-8333-333333333333"]','[]')->>'revision'),'1',
  'a policy is saved first (a policy-backed agent is not fenced to the cloud, so Macs can enrol): Mac A, then the cloud, then Mac B');
select set_config('p.local_a','24300000-0000-4000-8000-00000000000a',true);
select set_config('p.local_b','24300000-0000-4000-8000-00000000000b',true);
create temporary table local_begun on commit drop as
  select id,atum.matrix_local_executor_begin(current_setting('f.owner')::uuid,id,'enroll',current_setting('f.agent')::uuid,host) r
  from (values(current_setting('p.local_a')::uuid,'MAC-A'),(current_setting('p.local_b')::uuid,'MAC-B')) x(id,host);
select atum.matrix_executor_finish(current_setting('f.owner')::uuid,id,(r->>'operationId')::uuid,
  'Busy'||right(id::text,1),clock_timestamp()+interval '30 minutes') from local_begun;
create function pg_temp.mac_a_streak_start(p_ago interval) returns void language sql as $$
  update atum_private.matrix_lease_attempts set eligible_since=clock_timestamp()-p_ago where executor=current_setting('p.local_a')::uuid
$$;


-- ══ A. The cloud executor: the c2 restart and the c3 lost lease ═══════════════════════════════════
-- The holder's own turn: unchanged.  A busy holder is working, and is desired, so it is not asked to yield.
select ok(pg_temp.term() is not null,'the cloud executor holds the agent''s term');
select is((select state from atum.matrix_invocations where fence=current_setting('f.invocation')::uuid),'dispatched','and a turn is dispatched under it');
select is(pg_temp.activity('cloud'),'working','a holder with a turn in flight under its term is working (unchanged)');
create temporary table a_renew0 on commit drop as select pg_temp.cloud_acquire(pg_temp.term()::text) r;
select is((select r->>'held'||':'||pg_temp.yields(r)::text from a_renew0),'true:false','and keeps its term when it renews (unchanged)');
create temporary table old_term on commit drop as select pg_temp.term() token;

-- c2: the controller restarts and releases the term.  The dispatched turn is unexpired and nobody can commit it any more.
select pg_temp.cloud_release();
select ok(pg_temp.term() is null,'the term is gone (the controller released it)');
select ok((select state='dispatched' and expires_at>clock_timestamp() from atum.matrix_invocations where fence=current_setting('f.invocation')::uuid),
  'while its dispatched turn is still unexpired');
select is(pg_temp.activity('cloud'),'idle','without a live term that turn is not activity: the cloud destination is idle');
select is(pg_temp.desired(),'cloud','and the cloud is the desired destination');
select is(pg_temp.status()->'destinations'->'cloud'->>'state','ready','and shown ready, not busy');
create temporary table a_acquire on commit drop as select pg_temp.cloud_acquire() r;
select is((select coalesce(r->>'held','null')||':'||coalesce(r->>'reason','-') from a_acquire),'true:-',
  'the restarted controller''s next acquire is granted, not answered not_preferred');
select ok((select (r->>'leaseToken')::uuid is distinct from (select token from old_term) from a_acquire),'under a new term');
select is(pg_temp.activity('cloud'),'idle','the new term holds no turn: the old term''s turn is not its activity');
-- Why the dead term's turn must stay out of the holder's activity: the renewal that follows the acquire must not be asked to yield.
create temporary table a_renew1 on commit drop as select pg_temp.cloud_acquire(pg_temp.term()::text) r;
create temporary table a_renew2 on commit drop as select pg_temp.cloud_acquire(pg_temp.term()::text) r;
select is((select coalesce(r->>'held','null')||':'||pg_temp.yields(r)::text from a_renew1),'true:false',
  'the new term renews without being asked to yield (higher_priority) to nobody');
select is((select coalesce(r->>'held','null')||':'||pg_temp.yields(r)::text from a_renew2),'true:false','and again on the renewal after that');
select is(pg_temp.status()->>'state'||':'||coalesce(pg_temp.status()->>'current','-'),'working:cloud','and status shows the cloud working');
select is((select state from atum.matrix_invocations where fence=current_setting('f.invocation')::uuid),'dispatched',
  'the old turn itself is untouched: abandoning or requeueing it is the controller''s, not the platform''s');

-- A turn under the new term is the holder's own, and a busy holder is still never preempted.
select pg_temp.in_flight(current_setting('f.executor')::uuid,'$new-term','claimed',pg_temp.term());
select is(pg_temp.activity('cloud'),'working','a turn claimed under the new term makes the holder working');
select pg_temp.local_acquire(current_setting('p.local_a')::uuid);
select pg_temp.mac_a_streak_start(interval '6 minutes');
select pg_temp.local_acquire(current_setting('p.local_a')::uuid);
select ok(not pg_temp.yields(pg_temp.cloud_acquire(pg_temp.term()::text)),
  'and it keeps its term against a first-ranked Mac that has dwelled (a busy holder is never preempted)');
select is(pg_temp.status()->>'desired','cloud','and status keeps it the desired destination');
delete from atum.matrix_invocations where room='!busy:test' and event='$new-term';
-- The same turn, done: the idle holder is the one that yields to the Mac that has dwelled (so the busy turn was the only reason it did not).
update atum_private.matrix_lease_attempts set eligible_since=clock_timestamp()-interval '6 minutes' where executor=current_setting('p.local_a')::uuid;
select ok(pg_temp.yields(pg_temp.cloud_acquire(pg_temp.term()::text)),'once its turn is over the idle holder yields to the Mac that has dwelled');

-- A turn that is not tied to a term (an interactive admission: lease_token null) is still activity of its executor: only a dead term's
-- turn is ignored.
select pg_temp.reset_state();
select pg_temp.cloud_acquire();
select pg_temp.in_flight(current_setting('f.executor')::uuid,'$unstamped','claimed',null);
select is(pg_temp.activity('cloud'),'busy','a turn that carries no term still makes the live holder busy');
delete from atum.matrix_invocations where room='!busy:test' and event='$unstamped';

-- c3: the lease runs out (the controller cut off from the platform) instead of being released.
select pg_temp.reset_state();
select pg_temp.cloud_acquire();
create temporary table old_term2 on commit drop as select pg_temp.term() token;
select pg_temp.in_flight(current_setting('f.executor')::uuid,'$c3','dispatched',pg_temp.term());
select is(pg_temp.activity('cloud'),'working','the holder works a dispatched turn');
update atum_private.matrix_executor_leases set expires_at=clock_timestamp()-interval '1 second' where agent=current_setting('f.agent')::uuid;
select is(pg_temp.activity('cloud'),'idle','its lease runs out: the unexpired turn is no longer activity');
create temporary table c3_acquire on commit drop as select pg_temp.cloud_acquire() r;
select is((select coalesce(r->>'held','null')||':'||coalesce(r->>'reason','-') from c3_acquire),'true:-','and the next acquire is granted');
select ok((select (r->>'leaseToken')::uuid is distinct from (select token from old_term2) from c3_acquire),'under a new term');
select ok(not pg_temp.yields(pg_temp.cloud_acquire(pg_temp.term()::text)),'which renews without a yield');
delete from atum.matrix_invocations where room='!busy:test' and event='$c3';

-- ══ B. The Mac sibling arm ═══════════════════════════════════════════════════════════════════════
select pg_temp.policy_next('24300000-0000-4000-8000-000000000002',
  '["mac:22222222-2222-4222-8222-222222222222","mac:33333333-3333-4333-8333-333333333333","cloud"]','[]');
select pg_temp.reset_state();
-- Mac B holds the agent (nobody else is eligible), Mac A, ranked first, waits.
select is(pg_temp.local_acquire(current_setting('p.local_b')::uuid)->>'held','true','Mac B takes the agent');
create temporary table b_term on commit drop as select pg_temp.term() token;
select is(pg_temp.local_acquire(current_setting('p.local_a')::uuid)->>'held','false','Mac A, ranked first, is told to wait');
select pg_temp.mac_a_streak_start(interval '6 minutes');
select pg_temp.local_acquire(current_setting('p.local_a')::uuid);
select pg_temp.in_flight(current_setting('p.local_b')::uuid,'$mac-busy','dispatched',(select token from b_term));
select is(pg_temp.activity('mac:33333333-3333-4333-8333-333333333333'),'working','a Mac holder with a turn under its term is working (unchanged)');
select ok(not pg_temp.yields(pg_temp.local_acquire(current_setting('p.local_b')::uuid,(select token::text from b_term))),
  'and is not preempted by a first-ranked Mac that has dwelled (unchanged)');
update atum.matrix_invocations set state='completed',published_event='$mac-busy-done' where room='!busy:test' and event='$mac-busy';
select ok(pg_temp.yields(pg_temp.local_acquire(current_setting('p.local_b')::uuid,(select token::text from b_term))),
  'once the turn is over the idle holder yields to it');
delete from atum.matrix_invocations where room='!busy:test' and event='$mac-busy';

-- c2 for a Mac: its term is lost with a dispatched turn unexpired.  Mac A is not attempting, so Mac B is the only candidate.
select pg_temp.reset_state();
select is(pg_temp.local_acquire(current_setting('p.local_b')::uuid)->>'held','true','Mac B holds the agent again');
create temporary table b_term2 on commit drop as select pg_temp.term() token;
select pg_temp.in_flight(current_setting('p.local_b')::uuid,'$mac-c2','dispatched',(select token from b_term2));
delete from atum_private.matrix_executor_leases where agent=current_setting('f.agent')::uuid;
select ok(pg_temp.term() is null,'its term is lost');
select is(pg_temp.activity('mac:33333333-3333-4333-8333-333333333333'),'idle','the unexpired turn of a Mac with no live term is not activity');
create temporary table b_acquire on commit drop as select pg_temp.local_acquire(current_setting('p.local_b')::uuid) r;
select is((select coalesce(r->>'held','null')||':'||coalesce(r->>'reason','-') from b_acquire),'true:-','and its next acquire is granted');
select ok((select (r->>'leaseToken')::uuid is distinct from (select token from b_term2) from b_acquire),'under a new term');
create temporary table b_renew1 on commit drop as select pg_temp.local_acquire(current_setting('p.local_b')::uuid,pg_temp.term()::text) r;
create temporary table b_renew2 on commit drop as select pg_temp.local_acquire(current_setting('p.local_b')::uuid,pg_temp.term()::text) r;
select is((select coalesce(r->>'held','null')||':'||pg_temp.yields(r)::text from b_renew1),'true:false','which renews without a yield');
select is((select coalesce(r->>'held','null')||':'||pg_temp.yields(r)::text from b_renew2),'true:false','and again on the renewal after that');
delete from atum.matrix_invocations where room='!busy:test' and event='$mac-c2';

-- ══ C. A destination that is not the holder ══════════════════════════════════════════════════════
-- Mac B holds the agent.  The cloud executor has no term, and the fixture's dispatched turn of its dead term is still unexpired.
select ok(exists(select 1 from atum.matrix_invocations where fence=current_setting('f.invocation')::uuid and state='dispatched' and expires_at>clock_timestamp()),
  'the cloud executor''s old turn is still dispatched and unexpired');
select is(pg_temp.activity('cloud'),'idle','a destination that is not the holder is idle however many turns of dead terms it has');
select is(pg_temp.activity('mac:22222222-2222-4222-8222-222222222222'),'idle','as is the other Mac');
select is(pg_temp.activity('mac:33333333-3333-4333-8333-333333333333'),'idle','and the holder, which has no turn');
-- What is not tied to a term is in flight on its executor whoever holds the term (0224 pins the Mac case too).
select pg_temp.in_flight(current_setting('f.executor')::uuid,'$interactive-cloud','claimed',null);
select pg_temp.in_flight(current_setting('p.local_a')::uuid,'$interactive-mac','claimed',null);
select is(pg_temp.activity('cloud'),'busy','an interactive turn of the cloud executor, which does not hold the term, makes it busy');
select is(pg_temp.activity('mac:22222222-2222-4222-8222-222222222222'),'busy','and an interactive turn of Mac A, which does not hold it either, makes that Mac busy');
delete from atum.matrix_invocations where room='!busy:test' and event in ('$interactive-cloud','$interactive-mac');

-- The third in-flight shape: an answered turn whose answer is not published yet (state completed, published_event null, and no
-- cloud_invocation_outcomes row, so it was not failed, stopped or uncertain).  It is in flight like a claimed or dispatched one and
-- follows the same rule: of a live term it is the holder's work, of a dead term it is not activity.  (The adapted 0238 assertion covers
-- the live-term half only; this is where the dead-term half is pinned, and it fails on 0238's body, which calls it busy.)
-- The fixture's own dispatched turn of a long-dead term is spent first (expired), so that what follows is about the rows made here and the
-- live-term half can take its term on either body.
update atum.matrix_invocations set expires_at=clock_timestamp()-interval '1 second' where fence=current_setting('f.invocation')::uuid;
select pg_temp.reset_state();
select pg_temp.cloud_acquire();
create temporary table c2_old_term on commit drop as select pg_temp.term() token;
select pg_temp.in_flight(current_setting('f.executor')::uuid,'$answered','completed',pg_temp.term());
select ok(exists(select 1 from atum.matrix_invocations i where i.room='!busy:test' and i.event='$answered' and i.state='completed'
      and i.published_event is null and i.expires_at>clock_timestamp())
    and not exists(select 1 from atum_private.cloud_invocation_outcomes o join atum.matrix_invocations i on i.fence=o.invocation
      where i.room='!busy:test' and i.event='$answered'),
  'an answered turn is set up: completed, unpublished, unexpired, with no outcome row');
select is(pg_temp.activity('cloud'),'working','under the holder''s live term that turn is the holder''s work');
select pg_temp.cloud_release();
select ok(pg_temp.term() is null,'the term is released');
select is(pg_temp.activity('cloud'),'idle','the same row under a dead term is not activity: the cloud destination is idle');
create temporary table c2_acquire on commit drop as select pg_temp.cloud_acquire() r;
select is((select coalesce(r->>'held','null')||':'||coalesce(r->>'reason','-') from c2_acquire),'true:-','and the next acquire is granted');
select ok((select (r->>'leaseToken')::uuid is distinct from (select token from c2_old_term) from c2_acquire),'under a new term');
select ok(not pg_temp.yields(pg_temp.cloud_acquire(pg_temp.term()::text)),'which renews without a yield');
select is(pg_temp.activity('cloud'),'idle','and the new term does not own the old term''s answered turn');
delete from atum.matrix_invocations where room='!busy:test' and event='$answered';
-- The same shape with no term at all (an interactive admission) is the live executor's activity, as for a claimed turn.
select pg_temp.in_flight(current_setting('f.executor')::uuid,'$answered-interactive','completed',null);
select is(pg_temp.activity('cloud'),'busy','an answered, unpublished turn that carries no term still makes the live holder busy');
delete from atum.matrix_invocations where room='!busy:test' and event='$answered-interactive';
-- The Mac loop carries its own copy of the predicate.
select pg_temp.reset_state();
select pg_temp.local_acquire(current_setting('p.local_b')::uuid);
select pg_temp.in_flight(current_setting('p.local_b')::uuid,'$mac-answered','completed',pg_temp.term());
select is(pg_temp.activity('mac:33333333-3333-4333-8333-333333333333'),'working','a Mac holder with an answered, unpublished turn under its term is working');
delete from atum_private.matrix_executor_leases where agent=current_setting('f.agent')::uuid;
select is(pg_temp.activity('mac:33333333-3333-4333-8333-333333333333'),'idle','and once its term is lost that turn is not activity');
delete from atum.matrix_invocations where room='!busy:test' and event='$mac-answered';

-- ══ D. Production calls these paths as service_role ═════════════════════════════════════════════
select ok(has_function_privilege('service_role','atum.matrix_execution_status(uuid,uuid)','EXECUTE')
    and has_function_privilege('service_role','atum.cloud_controller_lease(uuid,jsonb)','EXECUTE')
    and has_function_privilege('service_role','atum.matrix_executor_lease(uuid,jsonb)','EXECUTE'),
  'the status read and both lease entry points are the service role''s');
select ok(not exists(select 1 from unnest(array[
    'atum_private.matrix_execution_inventory(uuid,uuid)','atum_private.matrix_execution_desired(uuid,uuid)',
    'atum_private.matrix_execution_policy_lease_gate(uuid,uuid,uuid,jsonb,jsonb)']) f(sig)
  where has_function_privilege('service_role',f.sig::regprocedure,'EXECUTE') or has_function_privilege('authenticated',f.sig::regprocedure,'EXECUTE')
    or has_function_privilege('anon',f.sig::regprocedure,'EXECUTE') or has_function_privilege('ledger_service',f.sig::regprocedure,'EXECUTE')
    or has_function_privilege('atum_drive_ingress',f.sig::regprocedure,'EXECUTE')),
  'and the inventory, desired and the lease gate are reachable by no API role (the replaced body keeps the privileges it had)');
-- The native harness runs as a superuser, which would hide a privilege the replaced body needs.  Run the c2 acquire, the Mac acquire and
-- the status read as the role the Shell uses.
select pg_temp.reset_state();
select pg_temp.cloud_acquire();
select pg_temp.in_flight(current_setting('f.executor')::uuid,'$svc-c2','dispatched',pg_temp.term());
delete from atum_private.matrix_executor_leases where agent=current_setting('f.agent')::uuid;
set local role service_role;
select atum.matrix_execution_status(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid)->'destinations'->'cloud'->>'state' as svc_cloud_state \gset
select atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',jsonb_build_object(
    'operation','acquire','executorId',current_setting('f.executor'),'protocol',3,
    'readiness',jsonb_build_object('runtimeRevision','64d4840438','capabilities','["browser","files","models","shell"]'::jsonb,'definitionRevision',7)))->>'held' as svc_cloud_held \gset
reset role;
select is(:'svc_cloud_state'::text,'ready','as service_role the status read shows the cloud destination ready, not busy');
select is(:'svc_cloud_held'::text,'true','and the cloud controller''s acquire after the lost term is granted');
delete from atum.matrix_invocations where room='!busy:test' and event='$svc-c2';
select pg_temp.reset_state();
select pg_temp.local_acquire(current_setting('p.local_b')::uuid);
select pg_temp.in_flight(current_setting('p.local_b')::uuid,'$svc-mac','dispatched',pg_temp.term());
delete from atum_private.matrix_executor_leases where agent=current_setting('f.agent')::uuid;
set local role service_role;
select atum.matrix_executor_lease(current_setting('f.owner')::uuid,jsonb_build_object(
    'operation','acquire','executorId',current_setting('p.local_b'),'protocol',2))->>'held' as svc_mac_held \gset
reset role;
select is(:'svc_mac_held'::text,'true','and so is a Mac''s acquire after its lost term');

select * from finish();
rollback;
