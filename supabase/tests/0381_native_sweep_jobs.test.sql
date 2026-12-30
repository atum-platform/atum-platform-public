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
select pg_temp.clear_claim();
update atum_private.agent_sweep_state set warmup_anchor_at=clock_timestamp()-interval '1 hour',
 warmup_next_index=1,warmup_next_due_at=clock_timestamp()-interval '55 minutes',next_due_at=clock_timestamp()+interval '1 hour'
 where agent=current_setting('f.agent')::uuid;
create temp table warm_state as select * from atum_private.agent_sweep_state where agent=current_setting('f.agent')::uuid;
select is((select scheduled_next_run_at from atum_private.agent_jobs where source_kind='sweep'),(select warmup_next_due_at from warm_state),'warm-up due is the exact durable pointer');
create temp table warm_arm as select atum.cloud_controller_agent_job_fire('16100000-0000-4000-8000-000000000001',current_setting('f.executor')::uuid,repeat('c',64),
 jsonb_build_object('profile','atum.controller-job-fire/1','operation','claim','leaseToken',(select r->>'leaseToken' from fl))) r;
create temp table warm_claim as select pg_temp.claim_v11((select (r#>>'{fire,arm,armId}')::uuid from warm_arm)) r;
select diag((select r::text from warm_claim));
select is((select r->>'occurrenceKind' from warm_claim),'warmup_nudge','native warm-up uses existing warm-up admission');
select is((select r->>'warmupNudgeIndex' from warm_claim),'1','warm-up index preserved');
select is((select next_due_at from atum_private.agent_sweep_state where agent=current_setting('f.agent')::uuid),(select next_due_at from warm_state),'warm-up claim preserves normal due');
select ok(not has_function_privilege('authenticated','atum_private.agent_sweep_job_project(uuid)','execute'),'projection cannot be called by an authenticated client');
update atum_private.agent_sweep_policy set managed_call_ceiling_micro_protons=100,google_call_ceiling_micro_protons=200;
update atum.cloud_trial_offers set compute_seconds=1800 where version=161;
update ledger.cloud_trial_grants set compute_total=20000 where owner=current_setting('f.owner')::uuid;
select atum.cloud_controller_agent('16100000-0000-4000-8000-000000000001',repeat('c',64),
 current_setting('f.executor')::uuid,jsonb_build_object('executorId',current_setting('f.executor'),
 'operation','take','leaseToken',(select r->>'leaseToken' from fl)));
create temp table dispatched as select atum.cloud_controller_agent_sweep('16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
 jsonb_build_object('profile','atum.agent-sweep/1.1','operation','dispatch','occurrenceId',(select r->>'occurrenceId' from warm_claim),
 'leaseToken',(select r->>'leaseToken' from fl),'activity',pg_temp.activity(floor(extract(epoch from clock_timestamp()-interval '11 minutes')*1000)::bigint))) r;
select diag((select r::text from dispatched));
select is((select r->>'decision' from dispatched),'dispatched','native warm-up dispatch uses existing authority');
select is((select r#>>'{authorization,budget,computeSeconds}' from dispatched),'1800','native warm-up reserves sweep compute budget, not routine budget');
select ok((select count(*)>1 from atum_private.agent_job_definitions where job_id='as_'||replace(current_setting('f.agent'),'-','')),'due changes retain immutable historical definitions');
select is((select count(*) from atum_private.agent_job_arms where state='fired' and occurrence is not null),2::bigint,'both normal and warm-up occurrences retain their durable arm links');
select * from finish();
rollback;
