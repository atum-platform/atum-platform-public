begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql

create function pg_temp.activity(p_last_dialogue bigint default null)
returns jsonb language sql as $$
  select jsonb_build_object(
    'lastOwnerEvent',null,
    'lastDialogueAt',case when p_last_dialogue is null then 'null'::jsonb else to_jsonb(p_last_dialogue) end,
    'busy',false,'pendingWork',false,'pendingApproval',false,'typing',false)
$$;

create function pg_temp.claim_v1(p_request uuid,p_last_dialogue bigint default null)
returns jsonb language sql as $$
  select atum_private.agent_sweep_claim(
    current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
    current_setting('s.assistant')::uuid,current_setting('f.executor')::uuid,'cloud',
    (select (r->>'leaseToken')::uuid from fl),clock_timestamp()+interval '2 minutes','{}'::jsonb,
    jsonb_build_object('profile','atum.agent-sweep/1','operation','claim','requestId',p_request,
      'leaseToken',(select r->>'leaseToken' from fl),'activity',pg_temp.activity(p_last_dialogue)),false)
$$;

create function pg_temp.claim_v11(p_request uuid,p_last_dialogue bigint default null)
returns jsonb language sql as $$
  select atum.cloud_controller_agent_sweep('16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
    jsonb_build_object('profile','atum.agent-sweep/1.1','operation','claim','requestId',p_request,
      'leaseToken',(select r->>'leaseToken' from fl),'activity',pg_temp.activity(p_last_dialogue)))
$$;

create function pg_temp.clear_claim() returns void language plpgsql as $$
begin
  update atum_private.cloud_agent_queue set state='dropped',terminal_reason='test_reset'
    where agent_principal=current_setting('f.agent')::uuid and state in ('queued','waiting_device','taken');
  update atum_private.cloud_occurrences set state='skipped',skip_reason='missed',lease_token=null,
      expires_at=least(expires_at,clock_timestamp()),updated_at=clock_timestamp()
    where agent=current_setting('f.agent')::uuid and kind in ('followup_sweep','warmup_nudge')
      and state in ('claimed','dispatched');
  update atum_private.agent_sweep_state set active_occurrence=null,checks_held=0,models_held=0,
      offers_held=0,model_micro_protons_held=0,updated_at=clock_timestamp()
    where agent=current_setting('f.agent')::uuid;
end $$;

-- Finish the fixture's ordinary foreground turn so it cannot mask sweep eligibility.
select atum.cloud_controller_invocation('16100000-0000-4000-8000-000000000001',jsonb_build_object(
  'operation','complete','executorId',current_setting('f.executor'),'protocol',3,'admission','automatic',
  'leaseToken',(select r->>'leaseToken' from fl),'roomId','!files:test','eventId','$files',
  'requestHash',repeat('a',64),'senderDevice','OWNER','invocationId',current_setting('f.invocation'),
  'outcome','answered','usage',jsonb_build_object('computeSeconds',1)));

select set_config('s.assistant',(select id::text from atum.assistants
  where owner_principal=current_setting('f.owner')::uuid and principal=current_setting('f.agent')::uuid),true);
select set_config('s.owner_zone',(select name from pg_timezone_names
  where extract(hour from clock_timestamp() at time zone name)::integer between 10 and 18
  order by (name like 'Etc/%') desc,name limit 1),true);
select atum.owner_time_zone_report(current_setting('f.owner')::uuid,current_setting('s.owner_zone'));
select atum_private.canonical_room_record(current_setting('f.owner')::uuid,null,
  current_setting('f.agent')::uuid,'!sweep-fairness:authority.test');
update atum_private.agent_sweep_policy set mode='all';
update atum_private.agent_sweep_state set next_due_at=clock_timestamp()-interval '1 second',
  next_judgment_at=null where agent=current_setting('f.agent')::uuid;


select is((select count(*) from atum_private.agent_jobs where source_kind='sweep'),0::bigint,'non-activated agents have no native sweep job');
create temp table preserved as select next_due_at,warmup_anchor_at,warmup_next_index,warmup_next_due_at from atum_private.agent_sweep_state where agent=current_setting('f.agent')::uuid;
select atum.cloud_controller_agent_routine_inventory('16100000-0000-4000-8000-000000000001',current_setting('f.executor')::uuid,repeat('c',64),
 '{"profile":"atum.controller-routine-inventory/1","generation":80,"schedules":[]}');
select atum.cloud_controller_agent_job_reconcile('16100000-0000-4000-8000-000000000001',current_setting('f.executor')::uuid,repeat('c',64),
 jsonb_build_object('profile','atum.controller-job-reconcile/2','operation','reconcile','leaseToken',(select r->>'leaseToken' from fl)));
select 'N6A_WIRE '||atum.cloud_controller_agent_jobs('16100000-0000-4000-8000-000000000001',current_setting('f.executor')::uuid,repeat('c',64))::text;
select is((select count(*) from atum_private.agent_jobs where source_kind='sweep'),1::bigint,'one sweep job per activated agent');
select ok((select (s.next_due_at,s.warmup_anchor_at,s.warmup_next_index,s.warmup_next_due_at) is not distinct from (p.next_due_at,p.warmup_anchor_at,p.warmup_next_index,p.warmup_next_due_at) from atum_private.agent_sweep_state s cross join preserved p where agent=current_setting('f.agent')::uuid),'activation preserves exact existing due and warm-up state');
select is((select scheduled_next_run_at from atum_private.agent_jobs where source_kind='sweep'),(select least(next_due_at,warmup_next_due_at) from preserved),'current pointer is existing earliest due');
select is((select atum_extension#>>'{execution,budgetClass}' from atum_private.agent_job_definitions d join atum_private.agent_jobs j using(job_id,definition_revision,definition_digest) where j.source_kind='sweep'),'sweep','sweep budget class');
select throws_ok($q$select pg_temp.claim_v11(gen_random_uuid())$q$,'P0001','matrix_denied','legacy producer is fenced after activation');
select is((select count(*) from atum_private.agent_job_arms where state='armed' and job_id='as_'||replace(current_setting('f.agent'),'-','')),1::bigint,'activation creates exactly one durable arm');
select is((select atum_extension#>>'{sweep,nextDueAt}' from atum_private.agent_job_definitions d join atum_private.agent_jobs j using(job_id,definition_revision,definition_digest) where j.source_kind='sweep'),
 (select floor(extract(epoch from next_due_at)*1000)::text from preserved),'extension contains exact existing normal due milliseconds');
select throws_ok($q$select atum.cloud_controller_agent_job_reconcile('16100000-0000-4000-8000-000000000001',current_setting('f.executor')::uuid,repeat('c',64),
 jsonb_build_object('profile','atum.controller-job-reconcile/2','operation','reconcile','leaseToken',(select r->>'leaseToken' from fl),'extra',true))$q$,
 '22023','matrix_invalid','activation rejects unknown fields');
create temp table arm_claim as select atum.cloud_controller_agent_job_fire('16100000-0000-4000-8000-000000000001',current_setting('f.executor')::uuid,repeat('c',64),
 jsonb_build_object('profile','atum.controller-job-fire/1','operation','claim','leaseToken',(select r->>'leaseToken' from fl))) r;
select ok((select r#>>'{fire,arm,armId}' is not null from arm_claim),'durable due sweep arm is claimable');
create temp table admitted as select pg_temp.claim_v11((select (r#>>'{fire,arm,armId}')::uuid from arm_claim)) r;
select is((select r->>'decision' from admitted),'claimed','arm routes into existing sweep admission');
select is((select schedule_id from atum_private.cloud_occurrences where id=(select (r->>'occurrenceId')::uuid from admitted)),'sys_followup_sweep_v1','original occurrence identity preserved');
select is((select state from atum_private.agent_job_arms where id=(select (r#>>'{fire,arm,armId}')::uuid from arm_claim)),'fired','admission and arm completion are atomic');
select is(pg_temp.claim_v11((select (r#>>'{fire,arm,armId}')::uuid from arm_claim))->>'occurrenceId',(select r->>'occurrenceId' from admitted),'retry returns the same occurrence');
select is((select count(*) from atum_private.cloud_occurrences where kind in ('followup_sweep','warmup_nudge')),1::bigint,'one sweep occurrence per due');
select throws_ok($q$select atum.cloud_controller_occurrence('16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
 jsonb_build_object('operation','claim','scheduleId','as_'||replace(current_setting('f.agent'),'-','')))$q$,'P0001','matrix_denied','generic routine admission refuses sweep jobs');

create function pg_temp.recover(p_arm uuid default null) returns jsonb language sql as $$
select atum.cloud_controller_agent_sweep('16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
 jsonb_build_object('profile','atum.agent-sweep-recovery/1','operation','recover','armId',p_arm,
 'leaseToken',(select r->>'leaseToken' from fl))) $$;
create temp table before_recovery as select checks_held,checks_used,models_held,models_used from atum_private.agent_sweep_state where agent=current_setting('f.agent')::uuid;
create temp table old_lease as select r from fl;
update atum_private.matrix_executor_leases set token=gen_random_uuid() where agent=current_setting('f.agent')::uuid;
update fl set r=jsonb_set(r,'{leaseToken}',to_jsonb((select token::text from atum_private.matrix_executor_leases where agent=current_setting('f.agent')::uuid)));
select is(pg_temp.recover()#>'{recovery,admission}',(select r from admitted),'lost response and fresh journal recover exact original admission');
select is(pg_temp.recover()#>>'{recovery,dispatchState}','claimed','successor can recover repeatedly before dispatch');
select is((select lease_token::text from atum_private.cloud_occurrences where id=(select (r->>'occurrenceId')::uuid from admitted)),(select r->>'leaseToken' from fl),'occurrence adopts current token');
select is((select count(*) from atum_private.cloud_occurrences where kind in ('followup_sweep','warmup_nudge')),1::bigint,'recovery never readmits');
select ok((select (s.checks_held,s.checks_used,s.models_held,s.models_used)=(b.checks_held,b.checks_used,b.models_held,b.models_used) from atum_private.agent_sweep_state s cross join before_recovery b where agent=current_setting('f.agent')::uuid),'recovery never charges budget');
select throws_ok($q$select atum.cloud_controller_agent_sweep('16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
 jsonb_build_object('profile','atum.agent-sweep-recovery/1','operation','recover','armId',null,'leaseToken',(select r->>'leaseToken' from old_lease)))$q$,'P0001','matrix_denied','old lease cannot recover');
select throws_ok($q$select pg_temp.recover(gen_random_uuid())$q$,'P0001','matrix_not_found','foreign or unknown arm is not readable');
update atum_private.agent_job_arms set agent=current_setting('f.owner')::uuid where occurrence=(select (r->>'occurrenceId')::uuid from admitted);
select throws_ok($q$select pg_temp.recover((select (r#>>'{fire,arm,armId}')::uuid from arm_claim))$q$,'P0001','matrix_not_found','another agent cannot recover arm');
update atum_private.agent_job_arms set agent=current_setting('f.agent')::uuid where occurrence=(select (r->>'occurrenceId')::uuid from admitted);
select 'N6B2_WIRE '||pg_temp.recover()::text;
update atum_private.agent_sweep_policy set managed_call_ceiling_micro_protons=100,google_call_ceiling_micro_protons=200;
update atum.cloud_trial_offers set compute_seconds=1800 where version=161;
update ledger.cloud_trial_grants set compute_total=20000 where owner=current_setting('f.owner')::uuid;
select atum.cloud_controller_agent('16100000-0000-4000-8000-000000000001',repeat('c',64),
 current_setting('f.executor')::uuid,jsonb_build_object('executorId',current_setting('f.executor'),
 'operation','take','leaseToken',(select r->>'leaseToken' from fl)));
create function pg_temp.dispatch() returns jsonb language sql as $$
select atum.cloud_controller_agent_sweep('16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
 jsonb_build_object('profile','atum.agent-sweep/1.1','operation','dispatch','occurrenceId',(select r->>'occurrenceId' from admitted),
 'leaseToken',(select r->>'leaseToken' from fl),'activity',pg_temp.activity(floor(extract(epoch from clock_timestamp()-interval '11 minutes')*1000)::bigint))) $$;
select is(pg_temp.dispatch()->>'decision','dispatched','successor dispatches adopted occurrence');
create temp table budget_after_dispatch as select checks_held,models_held,model_micro_protons_held from atum_private.agent_sweep_state where agent=current_setting('f.agent')::uuid;
select is(pg_temp.recover()#>>'{recovery,dispatchState}','dispatched','lost dispatch response is visible without redispatch');
select is(pg_temp.dispatch()->>'decision','defer','duplicate dispatch stays fenced');
select ok((select (s.checks_held,s.models_held,s.model_micro_protons_held)=(b.checks_held,b.models_held,b.model_micro_protons_held) from atum_private.agent_sweep_state s cross join budget_after_dispatch b where agent=current_setting('f.agent')::uuid),'recovery and retry do not double reserve budget');
update atum_private.agent_job_arms set sweep_home_id=gen_random_uuid() where occurrence=(select (r->>'occurrenceId')::uuid from admitted);
select throws_ok($q$select pg_temp.recover()$q$,'P0001','matrix_denied','different home denied');
update atum_private.agent_job_arms set sweep_home_id=null where occurrence=(select (r->>'occurrenceId')::uuid from admitted);
update atum_private.agent_job_arms set sweep_home_epoch=999 where occurrence=(select (r->>'occurrenceId')::uuid from admitted);
select throws_ok($q$select pg_temp.recover()$q$,'P0001','matrix_denied','different home epoch denied');
select * from finish();
rollback;
