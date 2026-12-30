begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(50);
-- 0361 makes saved policies the product default. This migration-level suite
-- keeps exercising 0224's explicit unsaved compatibility path in isolation.
do $$ begin
  if exists(select 1 from pg_trigger where tgname='matrix_execution_policy_default_assistant') then
    alter table atum.assistants disable trigger matrix_execution_policy_default_assistant;
    alter table atum.matrix_agents disable trigger matrix_execution_policy_default_agent;
    alter table atum_private.device_services disable trigger matrix_execution_policy_default_device;
    alter table atum.matrix_executors disable trigger matrix_execution_policy_default_executor;
  end if;
end $$;
\ir ../../scripts/cloud-file-test-fixture.sql

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text; v_detail text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text,v_detail=pg_exception_detail;
  return v_state||':'||v_msg||coalesce(':'||nullif(v_detail,''),'');
end $$;
create function pg_temp.policy(p_request uuid,p_revision bigint,p_order jsonb,p_disabled jsonb) returns jsonb
language sql as $$
  select atum.matrix_execution_policy_write(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
    jsonb_build_object('requestId',p_request,'expectedRevision',p_revision,'order',p_order,'disabled',p_disabled))
$$;
create function pg_temp.local_lease(p_executor uuid,p_token text default null) returns jsonb language sql as $$
  select atum.matrix_executor_lease(current_setting('f.owner')::uuid,jsonb_strip_nulls(jsonb_build_object(
    'operation','acquire','executorId',p_executor,'protocol',2,'leaseToken',p_token)))
$$;

select ok((select relrowsecurity from pg_class where oid='atum_private.matrix_execution_policies'::regclass)
    and (select relrowsecurity from pg_class where oid='atum_private.matrix_execution_policy_requests'::regclass)
    and not has_table_privilege('service_role','atum_private.matrix_execution_policies','SELECT'),
  'policy and replay state are private RLS tables');
select ok(has_function_privilege('service_role','atum.matrix_execution_policy_read(uuid,uuid)','EXECUTE')
    and has_function_privilege('service_role','atum.matrix_execution_policy_write(uuid,uuid,jsonb)','EXECUTE')
    and has_function_privilege('service_role','atum.matrix_execution_status(uuid,uuid)','EXECUTE')
    and not has_function_privilege('authenticated','atum.matrix_execution_policy_read(uuid,uuid)','EXECUTE'),
  'only the service composition reaches the owner policy/status RPCs');
select ok(not has_function_privilege('service_role','atum_private.matrix_executor_lease_pre_0224(uuid,jsonb)','EXECUTE')
    and not has_function_privilege('service_role','atum_private.cloud_controller_lease_pre_0224(uuid,jsonb)','EXECUTE')
    and not has_function_privilege('service_role','atum.cloud_controller_invocation_pre_0224(uuid,jsonb)','EXECUTE')
    and not has_function_privilege('service_role','atum_private.matrix_invocation_selected_pre_0224(uuid,jsonb,boolean)','EXECUTE'),
  'preserved predecessor bodies remain private');
select is((select r->>'held' from fl),'true','no-policy cloud lease keeps the pre-0224 result');
select is((select r->>'state' from fc),'claimed','no-policy invocation keeps the pre-0224 claim result');

create temporary table default_policy on commit drop as
  select atum.matrix_execution_policy_read(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid) r;
select is((select r->>'profile' from default_policy),'atum.execution-policy/1','the provider returns the frozen profile');
select is((select r->>'source' from default_policy),'default','an unsaved agent has the default source');
select is((select (r->>'revision')::integer from default_policy),0,'the default revision is zero');
select is((select r->'order' from default_policy),'["cloud"]'::jsonb,'cloud exists exactly once without registered Macs');

-- Two stable owner devices exist even before their local executors enroll.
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
select is(atum.matrix_execution_policy_read(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid)->'order',
  '["cloud","mac:22222222-2222-4222-8222-222222222222","mac:33333333-3333-4333-8333-333333333333"]'::jsonb,
  'default inventory is cloud then stable owner device-service IDs');

select set_config('p.request','22400000-0000-4000-8000-000000000001',true);
create temporary table saved on commit drop as select pg_temp.policy(current_setting('p.request')::uuid,0,
  '["mac:22222222-2222-4222-8222-222222222222","cloud","mac:33333333-3333-4333-8333-333333333333"]',
  '["mac:33333333-3333-4333-8333-333333333333"]') r;
select is((select r->>'source' from saved),'saved','the first complete policy is saved');
select is((select (r->>'revision')::integer from saved),1,'the first saved revision is one');
select is((select r->'order' from saved),
  '["mac:22222222-2222-4222-8222-222222222222","cloud","mac:33333333-3333-4333-8333-333333333333"]'::jsonb,
  'the saved owner order is byte-for-byte stable');
select is((select answering_mode from atum.matrix_agents where principal=current_setting('f.agent')::uuid),'cloud',
  'the compatibility field keeps the cloud entry point open without revoking Macs');
select is(pg_temp.policy(current_setting('p.request')::uuid,0,
  '["mac:22222222-2222-4222-8222-222222222222","cloud","mac:33333333-3333-4333-8333-333333333333"]',
  '["mac:33333333-3333-4333-8333-333333333333"]'),(select r from saved),
  'an exact request replay returns the accepted snapshot');
select is(pg_temp.policy(current_setting('p.request')::uuid,1,
  '["cloud","mac:22222222-2222-4222-8222-222222222222","mac:33333333-3333-4333-8333-333333333333"]','[]')->'_executionPolicyError'->>'reason',
  'request_conflict','one request ID cannot name another body');
select is(pg_temp.policy('22400000-0000-4000-8000-000000000002',0,
  '["cloud","mac:22222222-2222-4222-8222-222222222222","mac:33333333-3333-4333-8333-333333333333"]','[]')->'_executionPolicyError'->>'reason',
  'revision_conflict','a stale revision is fenced');
select is((pg_temp.policy('22400000-0000-4000-8000-000000000003',0,
  '["cloud","mac:22222222-2222-4222-8222-222222222222","mac:33333333-3333-4333-8333-333333333333"]','[]')->'_executionPolicyError'->>'revision')::integer,
  1,'revision conflicts include the current revision');
select is(pg_temp.policy('22400000-0000-4000-8000-000000000004',1,
  '["cloud","mac:22222222-2222-4222-8222-222222222222"]','[]')->'_executionPolicyError'->>'reason',
  'inventory_changed','a stale device inventory is distinct from a revision conflict');
select matches(pg_temp.err(format($q$select atum.matrix_execution_policy_write(%L,%L,
  '{"requestId":"22400000-0000-4000-8000-000000000005","expectedRevision":1,"order":["cloud","cloud"],"disabled":[]}'::jsonb)$q$,
  current_setting('f.owner'),current_setting('f.agent'))),'P0001:matrix_invalid:invalid','duplicate logical destinations are invalid');
select is(pg_temp.err(format($q$select atum.matrix_agent_set_answering_mode(%L,%L,'local','cloud')$q$,
  current_setting('f.owner'),current_setting('f.agent'))),'P0001:matrix_denied:upgrade_required',
  'the legacy mode switch cannot become a second writer after policy creation');

select set_config('p.local_a','22400000-0000-4000-8000-00000000000a',true);
select set_config('p.local_b','22400000-0000-4000-8000-00000000000b',true);
create temporary table local_begun on commit drop as
  select id,atum.matrix_local_executor_begin(current_setting('f.owner')::uuid,id,'enroll',
    current_setting('f.agent')::uuid,host) r
  from (values(current_setting('p.local_a')::uuid,'MAC-A'),(current_setting('p.local_b')::uuid,'MAC-B')) x(id,host);
select atum.matrix_executor_finish(current_setting('f.owner')::uuid,id,(r->>'operationId')::uuid,
  'Policy'||right(id::text,1),clock_timestamp()+interval '30 minutes') from local_begun;
select is((select count(*)::integer from atum.matrix_executors where id in (
    current_setting('p.local_a')::uuid,current_setting('p.local_b')::uuid) and state='active'),2,
  'policy-backed agents retain both active Mac executors');
select is((atum.matrix_executor_lease(current_setting('f.owner')::uuid,jsonb_build_object(
    'operation','acquire','executorId',current_setting('p.local_a')))->>'reason'),'upgrade_required',
  'a legacy local lease cannot bypass the saved policy');
select is(pg_temp.err(format($q$select atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',
    '{"operation":"acquire","executorId":"%s","protocol":3}'::jsonb)$q$,current_setting('f.executor'))),
  'P0001:matrix_invalid','a malformed cloud acquire still reaches predecessor validation');
insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,
    fence,state,expires_at)
  values('!policy:test','$busy',current_setting('f.agent')::uuid,current_setting('f.owner')::uuid,
    current_setting('p.local_b')::uuid,repeat('9',64),'MAC-B','Policyb',gen_random_uuid(),'claimed',clock_timestamp()+interval '1 minute');
select is((select i.activity from atum_private.matrix_execution_inventory(
    current_setting('f.owner')::uuid,current_setting('f.agent')::uuid) i
    where i.destination='mac:33333333-3333-4333-8333-333333333333'),'busy',
  'a non-holder with live work is busy rather than ready');
delete from atum.matrix_invocations where agent=current_setting('f.agent')::uuid and room='!policy:test' and event='$busy';

create temporary table mac_a_attempt on commit drop as
  select pg_temp.local_lease(current_setting('p.local_a')::uuid) r;
create temporary table mac_b_attempt on commit drop as
  select pg_temp.local_lease(current_setting('p.local_b')::uuid) r;
select is((select r->>'held' from mac_a_attempt),'false','the busy cloud term is not stolen by the preferred Mac');
select is(atum.matrix_execution_status(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid)->>'state','working',
  'an active turn retains its current cloud term after the policy edit');
select is(atum.matrix_execution_status(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid)->>'desired','cloud',
  'active-turn status names the retained holder as desired');

-- 0238: a candidate outranks a healthy holder only after it has been eligible continuously for the dwell
-- time. Mac A's lease attempts have run without a gap for six minutes (the column exists once 0238 is applied).
do $$ begin
  if exists(select 1 from information_schema.columns where table_schema='atum_private'
      and table_name='matrix_lease_attempts' and column_name='eligible_since') then
    execute format('update atum_private.matrix_lease_attempts set eligible_since=clock_timestamp()-interval ''6 minutes'' where executor=%L',
      current_setting('p.local_a'));
  end if;
end $$;
-- Finish the synthetic turn without replay. The next cloud renewal is a
-- visible yield and does not extend its old term.
update atum.matrix_invocations set state='completed',published_event='$policy-done'
  where fence=current_setting('f.invocation')::uuid;
insert into atum_private.cloud_invocation_outcomes(invocation,outcome,compute_seconds)
  values(current_setting('f.invocation')::uuid,'answered',1) on conflict(invocation) do nothing;
create temporary table cloud_yield on commit drop as
  select atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',jsonb_build_object(
    'operation','acquire','executorId',current_setting('f.executor'),'protocol',3,
    'leaseToken',(select r->>'leaseToken' from fl),'readiness',jsonb_build_object(
      'runtimeRevision','64d4840438','capabilities','["browser","files","models","shell"]'::jsonb,'definitionRevision',7))) r;
select is((select r->'selection'->>'yield' from cloud_yield),'true','an idle lower-ranked cloud holder is told to yield');
select is((select r->'selection'->>'reason' from cloud_yield),'higher_priority','yield has one closed policy reason');
select is(atum.matrix_execution_status(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid)->>'state','yielding',
  'owner status exposes the draining term');
select is(atum.matrix_execution_status(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid)->>'desired',
  'mac:22222222-2222-4222-8222-222222222222','the first ready enabled destination is desired');
update atum_private.cloud_enrollments set state='revoking' where executor=current_setting('f.executor')::uuid;
select is((atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',jsonb_build_object(
    'operation','acquire','executorId',current_setting('f.executor'),'protocol',3,
    'readiness',jsonb_build_object('runtimeRevision','64d4840438','capabilities','["browser","files","models","shell"]'::jsonb,'definitionRevision',7)))
  ->>'reason'),'not_eligible','authority loss reaches the predecessor refusal instead of a policy yield');
update atum_private.cloud_enrollments set state='active' where executor=current_setting('f.executor')::uuid;

select atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',jsonb_build_object(
  'operation','release','executorId',current_setting('f.executor'),'protocol',3,'leaseToken',(select r->>'leaseToken' from fl)));
create temporary table mac_a_held on commit drop as select pg_temp.local_lease(current_setting('p.local_a')::uuid) r;
select is((select r->>'held' from mac_a_held),'true','the preferred Mac acquires after exact-term release');
select ok((select r->'selection'->>'reason'='owner_policy' and r->'selection'->>'yield'='false' from mac_a_held),
  'local protocol 2 receives the same generation/yield seam as cloud');
select is(atum.matrix_execution_status(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid)->>'current',
  'mac:22222222-2222-4222-8222-222222222222','status exposes only the logical current Mac');
select ok(atum.matrix_execution_status(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid)::text
    !~* '"(executorId|leaseToken|credential|owner)"',
  'status leaks no executor, lease, credential or owner field');

create temporary table local_claim on commit drop as select atum.matrix_invocation(current_setting('f.owner')::uuid,jsonb_build_object(
  'operation','claim','executorId',current_setting('p.local_a'),'roomId','!policy:test','eventId','$active',
  'requestHash',repeat('d',64),'senderDevice','MAC-A','protocol',2,'admission','automatic',
  'leaseToken',(select r->>'leaseToken' from mac_a_held))) r;
select is((select r->>'state' from local_claim),'claimed','the selected Mac claims through the existing ledger');
create temporary table disabled_active on commit drop as select pg_temp.policy(
  '22400000-0000-4000-8000-000000000006',1,
  '["mac:22222222-2222-4222-8222-222222222222","cloud","mac:33333333-3333-4333-8333-333333333333"]',
  '["mac:22222222-2222-4222-8222-222222222222","cloud","mac:33333333-3333-4333-8333-333333333333"]') r;
select is((select (r->>'revision')::integer from disabled_active),2,'an all-disabled update advances the revision');
select is(atum.matrix_execution_status(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid)->>'state','working',
  'all-disabled does not delete a busy lease');
select is((atum.matrix_execution_status(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid)
    ->'destinations'->'mac:22222222-2222-4222-8222-222222222222'->>'state'),'working',
  'a disabled active holder remains representable as working');
update atum.matrix_invocations set state='completed',published_event='$active-done'
  where agent=current_setting('f.agent')::uuid and room='!policy:test' and event='$active';
create temporary table paused_release on commit drop as
  select pg_temp.local_lease(current_setting('p.local_a')::uuid,(select r->>'leaseToken' from mac_a_held)) r;
select is((select r->>'reason' from paused_release),'owner_disabled','the idle disabled holder releases instead of renewing');
select is(atum.matrix_execution_status(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid)->>'state','paused',
  'all-disabled becomes paused only after the active turn releases');

update atum_private.device_services set state='revoked',revoked_at=clock_timestamp(),revoke_seq=revoke_seq+1
  where device_service_id='33333333-3333-4333-8333-333333333333';
create temporary table revoked_term on commit drop as
with inserted as (
  insert into atum_private.matrix_executor_leases(agent,owner,executor,device,acquired_at,expires_at)
  select current_setting('f.agent')::uuid,current_setting('f.owner')::uuid,x.id,x.device,
    clock_timestamp(),clock_timestamp()+interval '90 seconds'
  from atum.matrix_executors x where x.id=current_setting('p.local_b')::uuid
  returning token
) select token from inserted;
select is((atum.matrix_executor_lease(current_setting('f.owner')::uuid,jsonb_build_object(
    'operation','acquire','executorId',current_setting('p.local_b'),'protocol',2,
    'leaseToken',(select token from revoked_term)))->>'reason'),'not_eligible',
  'a revoked Mac cannot retain its still-live predecessor lease');
select is((select count(*)::integer from atum_private.matrix_executor_leases
    where executor=current_setting('p.local_b')::uuid),0,
  'revoked-Mac refusal removes the blocking term');
select is(atum.matrix_execution_policy_read(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid)->'order',
  '["mac:22222222-2222-4222-8222-222222222222","cloud"]'::jsonb,
  'reads project a saved order onto current inventory without inventing a revision');
select is(atum.matrix_execution_policy_read(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid)->'disabled',
  '["mac:22222222-2222-4222-8222-222222222222","cloud"]'::jsonb,
  'retired devices leave the projected disabled set');
select is(pg_temp.policy('22400000-0000-4000-8000-000000000007',2,
  '["mac:22222222-2222-4222-8222-222222222222","cloud","mac:33333333-3333-4333-8333-333333333333"]','[]')
  ->'_executionPolicyError'->>'reason','inventory_changed','a write using retired inventory fails closed');

select is(pg_temp.err(format('select atum.matrix_execution_policy_read(%L,%L)',gen_random_uuid(),current_setting('f.agent'))),
  'P0001:matrix_denied','another owner cannot read this policy');
select ok((select count(*)=2 from atum_private.matrix_execution_policy_requests where owner=current_setting('f.owner')::uuid),
  'only accepted writes consume replay IDs');
select * from finish();
rollback;
