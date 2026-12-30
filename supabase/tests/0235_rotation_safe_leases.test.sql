begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(106);
-- Preserve this migration's explicit revision-zero fixture after 0361 makes
-- saved execution policies the default for newly created agents and Macs.
do $$ begin
  if exists(select 1 from pg_trigger where tgname='matrix_execution_policy_default_assistant') then
    alter table atum.assistants disable trigger matrix_execution_policy_default_assistant;
    alter table atum.matrix_agents disable trigger matrix_execution_policy_default_agent;
    alter table atum_private.device_services disable trigger matrix_execution_policy_default_device;
    alter table atum.matrix_executors disable trigger matrix_execution_policy_default_executor;
  end if;
end $$;
\ir ../../scripts/cloud-file-test-fixture.sql
-- The fixture's agent answers in the cloud. Its cloud executor holds the lease `fl` and a dispatched turn
-- `f.invocation` runs under that term, so the holder is busy until the turn is published.

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text; v_detail text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text,v_detail=pg_exception_detail;
  return v_state||':'||v_msg||coalesce(':'||nullif(v_detail,''),'');
end $$;
-- Rows written by the current transaction in every schema a lease or entitlement read could touch.
create function pg_temp.writes() returns bigint language sql as $$
  select coalesce(sum(n_tup_ins+n_tup_upd+n_tup_del),0)::bigint from pg_stat_xact_user_tables
  where schemaname in ('atum','atum_private','ledger','public','auth')
$$;
create function pg_temp.mark() returns void language sql as $$
  select set_config('w.mark',pg_temp.writes()::text,true)
$$;
create function pg_temp.since() returns bigint language sql as $$
  select pg_temp.writes()-current_setting('w.mark')::bigint
$$;
create function pg_temp.cloud_acquire(p_token text default null) returns jsonb language sql as $$
  select atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',jsonb_strip_nulls(jsonb_build_object(
    'operation','acquire','executorId',current_setting('f.executor'),'protocol',3,'leaseToken',p_token,
    'readiness',jsonb_build_object('runtimeRevision','64d4840438','capabilities','["browser","files","models","shell"]'::jsonb,'definitionRevision',7))))
$$;
create function pg_temp.local_acquire(p_executor uuid,p_token text default null) returns jsonb language sql as $$
  select atum.matrix_executor_lease(current_setting('f.owner')::uuid,jsonb_strip_nulls(jsonb_build_object(
    'operation','acquire','executorId',p_executor,'protocol',2,'leaseToken',p_token)))
$$;
create function pg_temp.status() returns jsonb language sql as $$
  select atum.matrix_execution_status(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid)
$$;
create function pg_temp.term() returns uuid language sql as $$
  select token from atum_private.matrix_executor_leases where agent=current_setting('f.agent')::uuid
$$;
create function pg_temp.rotate_cloud() returns text language sql as $$
  select atum.cloud_controller_session_begin('16100000-0000-4000-8000-000000000001',current_setting('f.executor')::uuid,repeat('c',64),'rotate')->>'operationId'
$$;
create function pg_temp.executor_state(p_executor uuid) returns text language sql as $$
  select state from atum.matrix_executors where id=p_executor
$$;
-- The running turn's model grant (minted by the fixture's dispatch) and the three calls it makes mid-turn.
create function pg_temp.grant_token() returns text language sql as $$
  select cloud_controller_operation->'grants'->'model'->>'token' from fd
$$;
create function pg_temp.grant_state() returns text language sql as $$
  select atum.cloud_model_grant_check(encode(extensions.digest(pg_temp.grant_token(),'sha256'),'hex'),
    '16100000-0000-4000-8000-000000000001',repeat('c',64))->>'state'
$$;
create function pg_temp.file_list_state() returns text language sql as $$
  select case when atum.cloud_controller_file_list('16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
    jsonb_build_object('operation','list','invocationId',current_setting('f.invocation'))) ? 'grants' then 'listed' else 'revoked' end
$$;
create function pg_temp.cursor_op(p_input jsonb) returns jsonb language sql as $$
  select atum.cloud_controller_room_cursors('16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
    p_input||jsonb_build_object('executorId',current_setting('f.executor')))
$$;
create function pg_temp.files_available() returns boolean language sql as $$
  select (atum.cloud_file_status(current_setting('f.owner')::uuid)->'agents'->0->>'available')::boolean
$$;

-- ── The predicate ────────────────────────────────────────────────────────────────────
select ok(atum_private.matrix_executor_serving('active','S',clock_timestamp()+interval '1 minute',clock_timestamp()-interval '1 day',clock_timestamp()),
  'an unexpired active session serves, however long ago it was last updated');
select ok(atum_private.matrix_executor_serving('rotating','S',clock_timestamp()+interval '1 minute',clock_timestamp()-interval '1 second',clock_timestamp()),
  'an unexpired rotating session that began a second ago serves');
select ok(not atum_private.matrix_executor_serving('rotating',null,clock_timestamp()+interval '1 minute',clock_timestamp(),clock_timestamp()),
  'a rotating executor without the session it is rotating does not serve');
select ok(not atum_private.matrix_executor_serving('rotating','S',clock_timestamp()-interval '1 second',clock_timestamp(),clock_timestamp())
    and not atum_private.matrix_executor_serving('active','S',clock_timestamp()-interval '1 second',clock_timestamp(),clock_timestamp())
    and not atum_private.matrix_executor_serving('active','S',null,clock_timestamp(),clock_timestamp()),
  'an expired or unset session never serves, rotating or not');
select ok(not exists(select 1 from unnest(array['creating','revoking','revoked',null]) s
    where atum_private.matrix_executor_serving(s,'S',clock_timestamp()+interval '1 minute',clock_timestamp(),clock_timestamp())),
  'creating, revoking, revoked and unknown executors never serve');
select ok(atum_private.matrix_executor_serving('rotating','S',clock_timestamp()+interval '1 minute',clock_timestamp()-interval '59 seconds',clock_timestamp())
    and not atum_private.matrix_executor_serving('rotating','S',clock_timestamp()+interval '1 minute',clock_timestamp()-interval '61 seconds',clock_timestamp())
    and not atum_private.matrix_executor_serving('rotating','S',clock_timestamp()+interval '1 minute',null,clock_timestamp()),
  'a rotation serves for a minute from its begin; a stuck rotation, or one with no begin time, does not');
select ok(has_function_privilege('service_role','atum_private.matrix_executor_serving(text,text,timestamptz,timestamptz,timestamptz)','EXECUTE')
    and not has_function_privilege('anon','atum_private.matrix_executor_serving(text,text,timestamptz,timestamptz,timestamptz)','EXECUTE')
    and not has_function_privilege('authenticated','atum_private.matrix_executor_serving(text,text,timestamptz,timestamptz,timestamptz)','EXECUTE')
    and not has_function_privilege('service_role','atum_private.cloud_trial_expire_ended(uuid)','EXECUTE')
    and not has_function_privilege('authenticated','atum_private.cloud_trial_expire_ended(uuid)','EXECUTE'),
  'the pure serving predicate runs for service_role only (matrix_participant_invocation is SECURITY INVOKER); the trial helper is private');
set local role service_role;
select atum_private.matrix_executor_serving('active','S',clock_timestamp()+interval '1 minute',clock_timestamp(),clock_timestamp()) as serving_as_service \gset
reset role;
select ok(:'serving_as_service'::boolean,
  'service_role, which the Shell uses for the invoker matrix_participant_invocation, can evaluate the serving predicate');
select ok(has_function_privilege('service_role','atum.matrix_execution_status(uuid,uuid)','EXECUTE')
    and has_function_privilege('service_role','atum.cloud_entitlement(uuid)','EXECUTE')
    and has_function_privilege('service_role','atum.cloud_controller_lease(uuid,jsonb)','EXECUTE')
    and has_function_privilege('service_role','atum.matrix_participant_invocation(uuid,jsonb,uuid,uuid)','EXECUTE')
    and not has_function_privilege('anon','atum.cloud_entitlement(uuid)','EXECUTE')
    and not has_function_privilege('authenticated','atum.matrix_execution_status(uuid,uuid)','EXECUTE'),
  'the replaced public entry points keep their service-only grants');
select ok((select bool_and(prosecdef and proconfig='{"search_path=pg_catalog, pg_temp"}') from pg_proc where oid in (
    'atum.cloud_entitlement(uuid)'::regprocedure,'atum.matrix_execution_status(uuid,uuid)'::regprocedure,
    'atum.cloud_controller_lease(uuid,jsonb)'::regprocedure,'atum_private.cloud_controller_lease_inner(uuid,jsonb)'::regprocedure,
    'atum_private.matrix_executor_lease_selected(uuid,jsonb,boolean,jsonb)'::regprocedure,
    'atum_private.matrix_execution_destination(uuid,uuid,uuid)'::regprocedure,
    'atum_private.matrix_execution_inventory(uuid,uuid)'::regprocedure,
    'atum_private.matrix_execution_policy_lease_gate(uuid,uuid,uuid,jsonb,jsonb)'::regprocedure,
    'atum_private.cloud_admission_expire_owner(uuid,integer)'::regprocedure,
    'atum_private.cloud_trial_expire_ended(uuid)'::regprocedure)),
  'every replaced definer body keeps its definer and search path');

-- ── Without a saved policy: a busy holder across its own rotation ─────────────────────
select is((select r->>'held' from fl),'true','the fixture holds a cloud term');
select ok(atum_private.matrix_cloud_holder_busy(current_setting('f.agent')::uuid,current_setting('f.executor')::uuid,pg_temp.term()),
  'the holder is busy: a turn is dispatched under its term');
select set_config('r.token',pg_temp.term()::text,true);
select set_config('r.op1',pg_temp.rotate_cloud(),true);
select is(pg_temp.executor_state(current_setting('f.executor')::uuid),'rotating','session_begin leaves the executor rotating with its old session');

-- The calls the running turn makes in the rotation second: its model grant, its file list, its room cursors and
-- the files-ready status all used to ask for state = 'active' and answer revoked / matrix_denied.
select is(pg_temp.grant_state(),'active','the turn''s model grant is live while its executor rotates (was revoked: the model call 401ed)');
select is(pg_temp.file_list_state(),'listed','the turn''s file list is served while its executor rotates (it goes through the grant check)');
select is(pg_temp.cursor_op('{"operation":"read"}')->>'profile','atum.cloud-room-cursors/1','a room-cursor read is served while its executor rotates');
select is(pg_temp.cursor_op('{"operation":"write","cursors":[{"roomId":"!rot:test","cursor":5}]}')->>'saved','true','and so is a cursor write');
select ok(pg_temp.files_available(),'cloud file readiness does not flicker to unavailable while the executor rotates');
savepoint stale_grant;
update atum.matrix_executors set expires_at=clock_timestamp()-interval '1 second' where id=current_setting('f.executor')::uuid;
select is(pg_temp.grant_state(),'revoked','the grant is revoked once the rotating executor''s old session has expired');
select is(pg_temp.file_list_state(),'revoked','and the file list with it');
select is(pg_temp.err($q$select pg_temp.cursor_op('{"operation":"read"}')$q$),'P0001:matrix_denied','and the cursor read is denied');
select ok(not pg_temp.files_available(),'and file readiness is false');
rollback to savepoint stale_grant;
savepoint stuck_grant;
update atum.matrix_executors set updated_at=clock_timestamp()-interval '2 minutes' where id=current_setting('f.executor')::uuid;
select is(pg_temp.grant_state(),'revoked','a rotation stuck for over a minute no longer authorizes model calls');
rollback to savepoint stuck_grant;
savepoint revoking_grant;
update atum.matrix_executors set state='revoking' where id=current_setting('f.executor')::uuid;
select is(pg_temp.grant_state(),'revoked','a revoking executor''s grant is revoked');
rollback to savepoint revoking_grant;
select is(pg_temp.grant_state(),'active','and the rolled-back rotation is live again');
create temporary table renew_rotating on commit drop as select pg_temp.cloud_acquire(current_setting('r.token')) r;
select is((select r->>'held' from renew_rotating),'true','a rotating cloud holder renews its term (was not_eligible: the running turn died)');
select is((select r->>'leaseToken' from renew_rotating),current_setting('r.token'),'the renewal keeps the exact term');
select is(pg_temp.term()::text,current_setting('r.token'),'the lease row is the same term after the rotation-time renewal');
select is(atum_private.matrix_cloud_holder_busy(current_setting('f.agent')::uuid,current_setting('f.executor')::uuid,pg_temp.term()),true,
  'the turn is still busy under that term');
select is(pg_temp.err(format($q$select atum.matrix_participant_invocation(%L,%L,null,null)$q$,current_setting('f.owner'),
    jsonb_build_object('operation','claim','roomId','!rot:test','eventId','$new','requestHash',repeat('b',64),
      'senderDevice','OWNER','executorId',current_setting('f.executor')))),
  'P0001:matrix_denied','a rotating executor takes no new work: claim is refused until finish');
select is(pg_temp.err(format($q$select atum.matrix_participant_invocation(%L,%L,null,null)$q$,current_setting('f.owner'),
    jsonb_build_object('operation','dispatch','roomId','!rot:test','eventId','$new','requestHash',repeat('b',64),
      'senderDevice','OWNER','executorId',current_setting('f.executor'),'invocationId',gen_random_uuid()))),
  'P0001:matrix_denied','a rotating executor takes no new work: dispatch is refused until finish');
select is(atum.cloud_controller_session_finish('16100000-0000-4000-8000-000000000001',current_setting('f.executor')::uuid,repeat('c',64),
  current_setting('r.op1')::uuid,'FileSession',clock_timestamp()+interval '30 minutes'),true,'finish returns the executor to active');
select is(pg_temp.executor_state(current_setting('f.executor')::uuid),'active','the executor is active on the new session');
select is(pg_temp.cloud_acquire(current_setting('r.token'))->>'leaseToken',current_setting('r.token'),
  'the same term survives the whole rotation');

-- A session that has run out refuses the lease and writes nothing: the busy term is not deleted.
update atum.matrix_executors set expires_at=clock_timestamp()-interval '1 second' where id=current_setting('f.executor')::uuid;
create temporary table expired_busy on commit drop as select pg_temp.cloud_acquire(current_setting('r.token')) r;
select is((select r->>'reason' from expired_busy),'not_eligible','an expired session is refused');
select is(pg_temp.term()::text,current_setting('r.token'),'a session-expiry refusal never deletes a busy term (no policy)');
update atum.matrix_executors set expires_at=clock_timestamp()+interval '30 minutes' where id=current_setting('f.executor')::uuid;

-- ── A saved policy: the gate, status, the guard ───────────────────────────────────────
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
    identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
    matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state,created_at)
select id,current_setting('f.owner')::uuid,label,'26.6.2',identity_key,atum_private.key_id(identity_key),
  approval_key,atum_private.key_id(approval_key),'@owner:authority.test',matrix_device,
  'aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,array['terminal'],array['test-controller'],'active',created_at
from (values
  ('22222222-2222-4222-8222-222222222222'::uuid,'Mac A','MAC-A',decode(repeat('11',91),'hex'),decode(repeat('12',91),'hex'),'2026-10-13T00:00:00Z'::timestamptz)
) d(id,label,matrix_device,identity_key,approval_key,created_at);
create temporary table saved on commit drop as select atum.matrix_execution_policy_write(
  current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,jsonb_build_object('requestId','23500000-0000-4000-8000-000000000001',
  'expectedRevision',0,'order','["cloud","mac:22222222-2222-4222-8222-222222222222"]'::jsonb,'disabled','[]'::jsonb)) r;
select is((select r->>'source' from saved),'saved','a policy is saved: the cloud destination first, one Mac behind it');
select is(pg_temp.term()::text,current_setting('r.token'),'saving the policy keeps the busy term');
select set_config('r.op2',pg_temp.rotate_cloud(),true);
select is(pg_temp.executor_state(current_setting('f.executor')::uuid),'rotating','the executor rotates again, now under a saved policy');
create temporary table gate_rotating on commit drop as select pg_temp.cloud_acquire(current_setting('r.token')) r;
select is((select r->>'held' from gate_rotating),'true','policy gate: the rotating busy holder renews');
select is((select r->>'leaseToken' from gate_rotating),current_setting('r.token'),'policy gate: it keeps the exact term');
select ok((select r->'selection' ? 'generation' from gate_rotating),'policy gate: the answer keeps the selection seam');
select pg_temp.mark();
create temporary table status_rotating on commit drop as select pg_temp.status() r;
select is(pg_temp.since(),0::bigint,'status writes nothing while the executor rotates');
select is((select r->>'state' from status_rotating),'working','status reports the rotating holder as working');
select is((select r->>'current' from status_rotating),'cloud','status keeps the cloud destination current');
select is((select r->'destinations'->'cloud'->>'state' from status_rotating),'working','the cloud destination stays working, not unavailable');
select is(pg_temp.term()::text,current_setting('r.token'),'a status read leaves the term alone');
select is((select array(select k from jsonb_object_keys(r) k order by k collate "C") from status_rotating),
  array['agentPrincipal','asOf','current','desired','destinations','disabled','order','policyRevision','profile','state'],
  'the status keeps exactly its frozen envelope keys');

-- The turn finishes during the rotation window: the outcome is recorded, then the turn is no longer busy.
select is((atum.matrix_participant_invocation(current_setting('f.owner')::uuid,jsonb_build_object(
    'operation','complete','roomId','!files:test','eventId','$files','requestHash',repeat('a',64),'senderDevice','OWNER',
    'executorId',current_setting('f.executor'),'invocationId',current_setting('f.invocation')),null,null)->>'state'),
  'completed','a rotating executor records the outcome of the turn it holds');
select is((atum.matrix_participant_invocation(current_setting('f.owner')::uuid,jsonb_build_object(
    'operation','published','roomId','!files:test','eventId','$files','requestHash',repeat('a',64),'senderDevice','OWNER',
    'executorId',current_setting('f.executor'),'invocationId',current_setting('f.invocation'),'publishedEvent','$published'),null,null)->>'publishedEvent'),
  '$published','and publishes it');
insert into atum_private.cloud_invocation_outcomes(invocation,outcome,compute_seconds)
  values(current_setting('f.invocation')::uuid,'answered',1) on conflict(invocation) do nothing;
select is(atum_private.matrix_cloud_holder_busy(current_setting('f.agent')::uuid,current_setting('f.executor')::uuid,pg_temp.term()),false,
  'the holder is idle once the turn is published');
-- The invocation guard: an idle rotating cloud executor is still the desired, eligible destination.
select lives_ok(format($q$select atum_private.matrix_execution_policy_invocation_guard(%L,%L,true)$q$,current_setting('f.owner'),
    jsonb_build_object('operation','claim','executorId',current_setting('f.executor'),'roomId','!guard:test','eventId','$g')::text),
  'the invocation guard admits a claim from a rotating executor with its session');
select is(atum_private.matrix_execution_destination(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,current_setting('f.executor')::uuid),
  'cloud','the destination of a rotating executor is its logical destination');
update atum.matrix_executors set state='creating' where id=current_setting('f.executor')::uuid;
select is(pg_temp.err(format($q$select atum_private.matrix_execution_policy_invocation_guard(%L,%L,true)$q$,current_setting('f.owner'),
    jsonb_build_object('operation','claim','executorId',current_setting('f.executor'),'roomId','!guard:test','eventId','$g')::text)),
  'P0001:matrix_denied:not_eligible','the guard still refuses an executor that is neither active nor rotating');
update atum.matrix_executors set state='rotating' where id=current_setting('f.executor')::uuid;
select is(atum.cloud_controller_session_finish('16100000-0000-4000-8000-000000000001',current_setting('f.executor')::uuid,repeat('c',64),
  current_setting('r.op2')::uuid,'FileSession',clock_timestamp()+interval '30 minutes'),true,'the second rotation finishes');

-- A busy holder whose session ran out keeps its term, through the gate and through status.
insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,fence,state,expires_at,lease_token)
  select '!busy:test','$busy',current_setting('f.agent')::uuid,current_setting('f.owner')::uuid,current_setting('f.executor')::uuid,
    repeat('9',64),'OWNER',x.device,gen_random_uuid(),'dispatched',clock_timestamp()+interval '10 minutes',pg_temp.term()
  from atum.matrix_executors x where x.id=current_setting('f.executor')::uuid;
select is(atum_private.matrix_cloud_holder_busy(current_setting('f.agent')::uuid,current_setting('f.executor')::uuid,pg_temp.term()),true,
  'a second turn runs under the term');
update atum.matrix_executors set expires_at=clock_timestamp()-interval '1 second' where id=current_setting('f.executor')::uuid;
select is(atum_private.matrix_execution_destination(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,current_setting('f.executor')::uuid),
  null,'an expired session has no destination');
create temporary table gate_expired_busy on commit drop as select pg_temp.cloud_acquire(pg_temp.term()::text) r;
select is((select r->>'reason' from gate_expired_busy),'not_eligible','policy gate: the expired session is refused');
select is(pg_temp.term()::text,current_setting('r.token'),'policy gate: a session-expiry refusal never deletes a busy term');
select is(pg_temp.cloud_acquire()->>'reason','not_eligible','policy gate: an acquire without a token is refused too, and still deletes nothing');
select is(pg_temp.term()::text,current_setting('r.token'),'the busy term is still there after the second refusal');
select pg_temp.mark();
create temporary table status_expired_busy on commit drop as select pg_temp.status() r;
select is(pg_temp.since(),0::bigint,'status writes nothing for a holder with no destination');
select is((select r->>'current' from status_expired_busy),null,'status reports no current destination for it');
select is(pg_temp.term()::text,current_setting('r.token'),'status leaves the busy term in place (it used to delete it)');
update atum.matrix_executors set expires_at=clock_timestamp()+interval '30 minutes' where id=current_setting('f.executor')::uuid;
update atum.matrix_invocations set state='completed',published_event='$busy-done' where agent=current_setting('f.agent')::uuid and room='!busy:test';

-- An idle holder whose session ran out loses its term (unchanged), and a Mac can take over a dead idle term.
update atum.matrix_executors set expires_at=clock_timestamp()-interval '1 second' where id=current_setting('f.executor')::uuid;
select is(atum_private.matrix_cloud_holder_busy(current_setting('f.agent')::uuid,current_setting('f.executor')::uuid,pg_temp.term()),false,
  'the holder is idle');
select set_config('p.local_a','23500000-0000-4000-8000-00000000000a',true);
create temporary table local_begun on commit drop as
  select atum.matrix_local_executor_begin(current_setting('f.owner')::uuid,current_setting('p.local_a')::uuid,'enroll',
    current_setting('f.agent')::uuid,'MAC-A') r;
select atum.matrix_executor_finish(current_setting('f.owner')::uuid,current_setting('p.local_a')::uuid,(select (r->>'operationId')::uuid from local_begun),
  'MacSession1',clock_timestamp()+interval '30 minutes');
select pg_temp.mark();
select pg_temp.status();
select is(pg_temp.since(),0::bigint,'status still writes nothing');
select is(pg_temp.term()::text,current_setting('r.token'),'status does not remove a dead idle holder either');
create temporary table mac_takeover on commit drop as select pg_temp.local_acquire(current_setting('p.local_a')::uuid) r;
select is((select r->>'held' from mac_takeover),'true','the lease path removes a dead idle holder: a Mac takes the term at once');
select isnt((select r->>'leaseToken' from mac_takeover),current_setting('r.token'),'the Mac holds a new term');
select is((select count(*)::integer from atum_private.matrix_executor_leases where agent=current_setting('f.agent')::uuid and executor=current_setting('f.executor')::uuid),
  0,'the dead holder''s row is gone');

-- A Mac rotates its own session: it renews, and the cloud destination, now idle, is not desired over it.
select set_config('r.mac_token',(select r->>'leaseToken' from mac_takeover),true);
create temporary table mac_rotate on commit drop as
  select atum.matrix_local_executor_begin(current_setting('f.owner')::uuid,current_setting('p.local_a')::uuid,'enroll',
    current_setting('f.agent')::uuid,'MAC-A') r;
select is((select r->>'action' from mac_rotate),'rotate','the Mac''s session is re-issued');
select is(pg_temp.executor_state(current_setting('p.local_a')::uuid),'rotating','the Mac is rotating');
create temporary table mac_renew on commit drop as select pg_temp.local_acquire(current_setting('p.local_a')::uuid,current_setting('r.mac_token')) r;
select is((select r->>'held' from mac_renew),'true','a rotating Mac renews its term (was matrix_denied)');
select is((select r->>'leaseToken' from mac_renew),current_setting('r.mac_token'),'with the exact term');
select is(pg_temp.status()->>'current','mac:22222222-2222-4222-8222-222222222222','status keeps the rotating Mac current');
select ok(pg_temp.status()->'destinations'->'mac:22222222-2222-4222-8222-222222222222'->>'state' in ('working','ready'),
  'the rotating Mac destination is not reported as stale');

-- A rotation that never finishes (the shell died between begin and finish, or MAS's answer was unusable and the
-- shell left it pending) stops serving after a minute.  Before 0235 such an executor was not eligible at all and
-- the agent failed over; unbounded, it would keep the lease and stay desired while every claim it makes is refused.
savepoint stuck_idle;
update atum.matrix_executors set expires_at=clock_timestamp()+interval '30 minutes' where id=current_setting('f.executor')::uuid;
update atum.matrix_executors set updated_at=clock_timestamp()-interval '2 minutes' where id=current_setting('p.local_a')::uuid;
select is(atum_private.matrix_execution_destination(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,current_setting('p.local_a')::uuid),
  null,'a rotation stuck for over a minute has no destination');
select is(pg_temp.status()->>'current',null,'status no longer reports the stuck, idle Mac as the current holder');
select is(pg_temp.status()->'desired',to_jsonb('cloud'::text),'and the eligible cloud destination is the desired one');
create temporary table stuck_idle_cloud on commit drop as select pg_temp.cloud_acquire() r;
select is((select r->>'held' from stuck_idle_cloud),'true','the idle stuck holder is replaced: the cloud takes the term');
select isnt((select r->>'leaseToken' from stuck_idle_cloud),current_setting('r.mac_token'),'under a new term');
select is((select count(*)::integer from atum_private.matrix_executor_leases where executor=current_setting('p.local_a')::uuid),0,
  'and the stuck holder''s row is gone');
rollback to savepoint stuck_idle;
-- A holder that is busy keeps its term whatever its rotation does (the term ends at its own expiry).
savepoint stuck_busy;
insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,fence,state,expires_at,lease_token)
  select '!stuckbusy:test','$stuckbusy',current_setting('f.agent')::uuid,current_setting('f.owner')::uuid,current_setting('p.local_a')::uuid,
    repeat('7',64),'MAC-A',x.device,gen_random_uuid(),'dispatched',clock_timestamp()+interval '10 minutes',current_setting('r.mac_token')::uuid
  from atum.matrix_executors x where x.id=current_setting('p.local_a')::uuid;
update atum.matrix_executors set updated_at=clock_timestamp()-interval '2 minutes' where id=current_setting('p.local_a')::uuid;
create temporary table stuck_busy_cloud on commit drop as select pg_temp.cloud_acquire() r;
select is((select r->>'held' from stuck_busy_cloud),'false','another executor does not displace a busy holder whose rotation is stuck');
select is(pg_temp.term()::text,current_setting('r.mac_token'),'the busy holder''s term is still there');
rollback to savepoint stuck_busy;
-- ... and a rotation inside its minute changes nothing for anyone.
update atum.matrix_executors set updated_at=clock_timestamp()-interval '30 seconds' where id=current_setting('p.local_a')::uuid;
select is(pg_temp.status()->>'current','mac:22222222-2222-4222-8222-222222222222','a rotation 30 seconds old still keeps the Mac current');
select atum.matrix_executor_finish(current_setting('f.owner')::uuid,current_setting('p.local_a')::uuid,(select (r->>'operationId')::uuid from mac_rotate),
  'MacSession1',clock_timestamp()+interval '30 minutes');

-- A busy Mac holder is not displaced by another executor, rotating or not.
insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,fence,state,expires_at,lease_token)
  select '!macbusy:test','$macbusy',current_setting('f.agent')::uuid,current_setting('f.owner')::uuid,current_setting('p.local_a')::uuid,
    repeat('8',64),'MAC-A',x.device,gen_random_uuid(),'dispatched',clock_timestamp()+interval '10 minutes',current_setting('r.mac_token')::uuid
  from atum.matrix_executors x where x.id=current_setting('p.local_a')::uuid;
update atum.matrix_executors set expires_at=clock_timestamp()+interval '30 minutes' where id=current_setting('f.executor')::uuid;
update atum.matrix_executors set expires_at=clock_timestamp()-interval '1 second' where id=current_setting('p.local_a')::uuid;
create temporary table cloud_vs_dead_busy_mac on commit drop as select pg_temp.cloud_acquire() r;
select is((select r->>'held' from cloud_vs_dead_busy_mac),'false','another executor does not displace a busy holder whose session ran out');
select is(pg_temp.term()::text,current_setting('r.mac_token'),'the busy Mac term is still there');
update atum.matrix_executors set expires_at=clock_timestamp()+interval '30 minutes' where id=current_setting('p.local_a')::uuid;

-- ── Entitlement is a read; admission and status record the end of a trial ──────────────
create function pg_temp.owner_with_trial(p_name text) returns jsonb language plpgsql as $$
declare v_owner uuid; v_agent uuid;
begin
  v_owner:=(atum.matrix_resolve_principal('https://authority.test/',p_name)->>'principal')::uuid;
  v_agent:=atum.matrix_assign_agent(v_owner,'https://authority.test/',lower(p_name)||'-agent','@'||lower(p_name)||'-agent:authority.test');
  perform ledger.grant_promo(v_owner,1000000000,'rotation-wallet','rotation-wallet:'||p_name);
  insert into atum.cloud_trials(owner,offer_version,state,starts_at,ends_at,accepted_at)
    values(v_owner,161,'active',clock_timestamp()-interval '8 days',clock_timestamp()-interval '1 day',clock_timestamp()-interval '8 days');
  return jsonb_build_object('owner',v_owner,'agent',v_agent);
end $$;
create function pg_temp.trial_state(p_owner uuid) returns text language sql as $$
  select state from atum.cloud_trials where owner=p_owner
$$;
create function pg_temp.admit(p_t jsonb,p_key text) returns jsonb language sql as $$
  select atum.cloud_admission_reserve((p_t->>'owner')::uuid,(p_t->>'agent')::uuid,
    jsonb_build_object('kind','turn','roomId','!late:test','eventId','$'||p_key),p_key,600,60)
$$;

-- Positive control: the write counter sees a write.
select pg_temp.mark();
update atum.cloud_trial_offers set concurrent_tasks=concurrent_tasks where version=161;
select cmp_ok(pg_temp.since(),'>',0::bigint,'the write counter sees a write (positive control)');

select set_config('t.one',pg_temp.owner_with_trial('01JDRVCMPNXQ7R8S9T0V2W3X4A')::text,true);
select is(pg_temp.trial_state((current_setting('t.one')::jsonb->>'owner')::uuid),'active','a trial past its end is still stored active');
select pg_temp.mark();
create temporary table ent_one on commit drop as select atum.cloud_entitlement((current_setting('t.one')::jsonb->>'owner')::uuid) r;
create temporary table ent_two on commit drop as select atum.cloud_entitlement((current_setting('t.one')::jsonb->>'owner')::uuid) r;
select is(pg_temp.since(),0::bigint,'two entitlement checks after the end write nothing');
select is((select r from ent_one),'{"effective":"paid"}'::jsonb,'historical trial expiry does not block wallet access');
select is((select r from ent_two),(select r from ent_one),'and reads the same twice');
select is(pg_temp.trial_state((current_setting('t.one')::jsonb->>'owner')::uuid),'active','the check left the trial row alone');
select pg_temp.mark();
select atum.matrix_execution_status((current_setting('t.one')::jsonb->>'owner')::uuid,(current_setting('t.one')::jsonb->>'agent')::uuid);
select is(pg_temp.since(),0::bigint,'execution status after the end of a trial writes nothing');
select is(pg_temp.trial_state((current_setting('t.one')::jsonb->>'owner')::uuid),'active','and does not end the trial');
select is(atum.cloud_status((current_setting('t.one')::jsonb->>'owner')::uuid)->'trial','null'::jsonb,'cloud_status advertises no trial');
select is(pg_temp.trial_state((current_setting('t.one')::jsonb->>'owner')::uuid),'active','status leaves historical evidence unchanged');

select set_config('t.two',pg_temp.owner_with_trial('01JDRVCMPNXQ7R8S9T0V2W3X4B')::text,true);
select is(pg_temp.admit(current_setting('t.two')::jsonb,'late-two')->>'funding','wallet',
  'admission after historical trial expiry uses the wallet');
select is(pg_temp.trial_state((current_setting('t.two')::jsonb->>'owner')::uuid),'expired','admission recovery records the historical end without blocking wallet funding');

select set_config('t.three',pg_temp.owner_with_trial('01JDRVCMPNXQ7R8S9T0V2W3X4C')::text,true);
insert into atum.cloud_paid_access(owner,paid_through) values((current_setting('t.three')::jsonb->>'owner')::uuid,clock_timestamp()+interval '30 days');
select pg_temp.mark();
select is(atum.cloud_entitlement((current_setting('t.three')::jsonb->>'owner')::uuid)->>'effective','paid','an ended trial with paid access reads as paid');
select is(pg_temp.since(),0::bigint,'and writes nothing');
select is(pg_temp.admit(current_setting('t.three')::jsonb,'late-three')->>'funding','wallet',
  'wallet admission needs no legacy opt-in even with a paid row');
select is(pg_temp.trial_state((current_setting('t.three')::jsonb->>'owner')::uuid),'expired','admission recovery records the historical end without blocking wallet funding');

select set_config('t.four',pg_temp.owner_with_trial('01JDRVCMPNXQ7R8S9T0V2W3X4D')::text,true);
select is(atum_private.cloud_trial_expire_ended((current_setting('t.four')::jsonb->>'owner')::uuid),1,'the helper ends exactly the current ended trial');
select is(atum_private.cloud_trial_expire_ended((current_setting('t.four')::jsonb->>'owner')::uuid),0,'and nothing the second time');
select is(atum_private.cloud_trial_expire_ended(gen_random_uuid()),0,'and nothing for an owner with no trial');

select * from finish();
rollback;
