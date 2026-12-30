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
create function pg_temp.claim_v11(p_request uuid,p_last_dialogue bigint default null)
returns jsonb language sql as $$
  select atum.cloud_controller_agent_sweep('16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
    jsonb_build_object('profile','atum.agent-sweep/1.1','operation','claim','requestId',p_request,
      'leaseToken',(select r->>'leaseToken' from fl),'activity',pg_temp.activity(p_last_dialogue)))
$$;
create function pg_temp.fire() returns jsonb language sql as $$
  select atum.cloud_controller_agent_job_fire('16100000-0000-4000-8000-000000000001',current_setting('f.executor')::uuid,repeat('c',64),
    jsonb_build_object('profile','atum.controller-job-fire/1','operation','claim','leaseToken',(select r->>'leaseToken' from fl)))
$$;
create function pg_temp.armed() returns bigint language sql as $$
  select count(*) from atum_private.agent_job_arms where state='armed' and job_id='as_'||replace(current_setting('f.agent'),'-','')
$$;
create function pg_temp.due_now() returns void language sql as $$
  update atum_private.agent_sweep_state set next_due_at=clock_timestamp()-interval '1 second',next_judgment_at=null
    where agent=current_setting('f.agent')::uuid
$$;
create function pg_temp.dispatch(p_occurrence uuid) returns jsonb language sql as $$
  select atum.cloud_controller_agent_sweep('16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
    jsonb_build_object('profile','atum.agent-sweep/1.1','operation','dispatch','occurrenceId',p_occurrence,
    'leaseToken',(select r->>'leaseToken' from fl),'activity',pg_temp.activity(floor(extract(epoch from clock_timestamp()-interval '11 minutes')*1000)::bigint)))
$$;

-- Finish the fixture's ordinary foreground turn so it cannot mask sweep eligibility.
select atum.cloud_controller_invocation('16100000-0000-4000-8000-000000000001',jsonb_build_object(
  'operation','complete','executorId',current_setting('f.executor'),'protocol',3,'admission','automatic',
  'leaseToken',(select r->>'leaseToken' from fl),'roomId','!files:test','eventId','$files',
  'requestHash',repeat('a',64),'senderDevice','OWNER','invocationId',current_setting('f.invocation'),
  'outcome','answered','usage',jsonb_build_object('computeSeconds',1)));
select set_config('s.owner_zone',(select name from pg_timezone_names
  where extract(hour from clock_timestamp() at time zone name)::integer between 10 and 18
  order by (name like 'Etc/%') desc,name limit 1),true);
select atum.owner_time_zone_report(current_setting('f.owner')::uuid,current_setting('s.owner_zone'));
select atum_private.canonical_room_record(current_setting('f.owner')::uuid,null,
  current_setting('f.agent')::uuid,'!sweep-liveness:authority.test');
update atum_private.agent_sweep_policy set mode='all';
select pg_temp.due_now();
select atum.cloud_controller_agent_routine_inventory('16100000-0000-4000-8000-000000000001',current_setting('f.executor')::uuid,repeat('c',64),
 '{"profile":"atum.controller-routine-inventory/1","generation":85,"schedules":[]}');
select atum.cloud_controller_agent_job_reconcile('16100000-0000-4000-8000-000000000001',current_setting('f.executor')::uuid,repeat('c',64),
 jsonb_build_object('profile','atum.controller-job-reconcile/2','operation','reconcile','leaseToken',(select r->>'leaseToken' from fl)));
select is(pg_temp.armed(),1::bigint,'activated agent starts with one due arm');

-- A. An admission that expires before it is taken (controller lost between claim and take).
create temp table a_fire as select pg_temp.fire() r;
create temp table a_admit as select pg_temp.claim_v11((select (r#>>'{fire,arm,armId}')::uuid from a_fire)) r;
select is((select r->>'decision' from a_admit),'claimed','native arm admits one occurrence');
update atum_private.cloud_occurrences set expires_at=clock_timestamp()-interval '1 second'
  where id=(select (r->>'occurrenceId')::uuid from a_admit);
select is(pg_temp.fire()->'fire','null'::jsonb,'no due arm is handed back while the next due is in the future');
select is((select state||':'||skip_reason from atum_private.cloud_occurrences where id=(select (r->>'occurrenceId')::uuid from a_admit)),
  'skipped:missed','fire claim retires the expired undispatched admission with existing recovery');
select ok((select active_occurrence is null and next_due_at>clock_timestamp() from atum_private.agent_sweep_state
  where agent=current_setting('f.agent')::uuid),'active occurrence cleared and next due moved to the next boundary');
select is(pg_temp.armed(),1::bigint,'the job is re-armed at the new due instant');
select is((select occurrence_at_ms from atum_private.agent_job_arms where state='armed' and job_id='as_'||replace(current_setting('f.agent'),'-','')),
  (select floor(extract(epoch from least(next_due_at,warmup_next_due_at))*1000)::bigint from atum_private.agent_sweep_state where agent=current_setting('f.agent')::uuid),
  'new arm instant is the recovered due instant');
select pg_temp.due_now();
create temp table a2_fire as select pg_temp.fire() r;
select ok((select r#>>'{fire,arm,armId}' is not null from a2_fire),'sweeps resume: the next due arm is claimable');
create temp table a2_admit as select pg_temp.claim_v11((select (r#>>'{fire,arm,armId}')::uuid from a2_fire)) r;
select is((select r->>'decision' from a2_admit),'claimed','the resumed arm admits a new occurrence');

-- B. A dispatched occurrence whose controller never settles (lost mid-run).
update atum_private.agent_sweep_policy set managed_call_ceiling_micro_protons=100,google_call_ceiling_micro_protons=200;
update atum.cloud_trial_offers set compute_seconds=1800 where version=161;
update ledger.cloud_trial_grants set compute_total=20000 where owner=current_setting('f.owner')::uuid;
select atum.cloud_controller_agent('16100000-0000-4000-8000-000000000001',repeat('c',64),
 current_setting('f.executor')::uuid,jsonb_build_object('executorId',current_setting('f.executor'),
 'operation','take','leaseToken',(select r->>'leaseToken' from fl)));
select is(pg_temp.dispatch((select (r->>'occurrenceId')::uuid from a2_admit))->>'decision','dispatched','resumed occurrence dispatches');
create temp table b_before as select models_used from atum_private.agent_sweep_state where agent=current_setting('f.agent')::uuid;
update atum_private.cloud_occurrences set expires_at=clock_timestamp()-interval '1 second'
  where id=(select (r->>'occurrenceId')::uuid from a2_admit);
select pg_temp.fire();
select is((select state||':'||outcome from atum_private.cloud_occurrences where id=(select (r->>'occurrenceId')::uuid from a2_admit)),
  'completed:uncertain','expired dispatch settles uncertain through existing recovery');
select ok((select s.active_occurrence is null and s.models_used=b.models_used+1 from atum_private.agent_sweep_state s cross join b_before b
  where s.agent=current_setting('f.agent')::uuid),'uncertain dispatch keeps the conservative model charge and frees the agent');
select is(pg_temp.armed(),1::bigint,'re-armed after the uncertain settlement');

-- C. A claim-time defer must not hand the same arm back on every tick.
select pg_temp.due_now();
create temp table c_fire as select pg_temp.fire() r;
create temp table c_defer as select pg_temp.claim_v11((select (r#>>'{fire,arm,armId}')::uuid from c_fire),
  floor(extract(epoch from clock_timestamp()-interval '1 minute')*1000)::bigint) r;
select is((select r->>'reason' from c_defer),'owner_active','recent owner dialogue defers admission');
select is((select state from atum_private.agent_job_arms where id=(select (r#>>'{fire,arm,armId}')::uuid from c_fire)),'cancelled',
  'the deferred arm is retired');
select ok((select least(next_due_at,warmup_next_due_at)>clock_timestamp()
    and floor(extract(epoch from least(next_due_at,warmup_next_due_at))*1000)::bigint>(select (r#>>'{fire,arm,occurrenceAt}')::bigint from c_fire)
  from atum_private.agent_sweep_state where agent=current_setting('f.agent')::uuid),'the deferred instant is no longer due');
select ok((select greatest(floor(extract(epoch from next_due_at)*1000),coalesce(floor(extract(epoch from warmup_next_due_at)*1000),0))::bigint
  >=(select (r->>'notBefore')::bigint from c_defer) from atum_private.agent_sweep_state where agent=current_setting('f.agent')::uuid),
  'the deferred due pointer moved to the defer notBefore');
select is(pg_temp.fire()->'fire','null'::jsonb,'the deferred sweep no longer occupies the head of the fire queue');
select is(pg_temp.armed(),1::bigint,'exactly one arm waits at the deferred instant');
select is((select occurrence_at_ms from atum_private.agent_job_arms where state='armed' and job_id='as_'||replace(current_setting('f.agent'),'-','')),
  (select floor(extract(epoch from least(next_due_at,warmup_next_due_at))*1000)::bigint from atum_private.agent_sweep_state where agent=current_setting('f.agent')::uuid),
  'the waiting arm binds to the same instant the next admission records');
select pg_temp.due_now();
create temp table c2_fire as select pg_temp.fire() r;
select is((select r->>'decision' from (select pg_temp.claim_v11((select (r#>>'{fire,arm,armId}')::uuid from c2_fire)) r) x),'claimed',
  'after the defer window the re-armed instant admits normally');
select is((select count(*) from atum_private.cloud_occurrences where kind in ('followup_sweep','warmup_nudge')
  and state in ('claimed','dispatched')),1::bigint,'one live sweep occurrence at a time');

-- D. A routine paused and resumed before its next run re-arms the same instant. The arm key
-- (0380) ignores state, so the cancelled arm must be revived rather than collide with it.
update atum_private.agent_routine_seed_settings set enabled=false where agent is null;
create temp table d_routine as select atum.matrix_agent_routine_mutate(current_setting('f.owner')::uuid,
  (select id from atum.assistants where principal=current_setting('f.agent')::uuid),jsonb_build_object(
    'operation','create','requestId','38500000-0000-4000-8000-000000000001','title','Resume brief',
    'instruction','Summarize priorities.','schedule',jsonb_build_object('kind','daily','hour',9,'minute',30),
    'timezone','Asia/Ho_Chi_Minh','enabled',true,'notifications',true)) r;
select set_config('d.job','ar_'||replace((select r->'routine'->>'id' from d_routine),'-',''),true);
create function pg_temp.reconcile2() returns jsonb language sql as $$
  select atum.cloud_controller_agent_job_reconcile('16100000-0000-4000-8000-000000000001',current_setting('f.executor')::uuid,repeat('c',64),
    jsonb_build_object('profile','atum.controller-job-reconcile/2','operation','reconcile','leaseToken',(select r->>'leaseToken' from fl)))
$$;
create function pg_temp.routine_enabled(p_enabled boolean,p_request uuid,p_revision bigint) returns jsonb language sql as $$
  select atum.matrix_agent_routine_mutate(current_setting('f.owner')::uuid,
    (select id from atum.assistants where principal=current_setting('f.agent')::uuid),jsonb_build_object(
      'operation','update','requestId',p_request,'routineId',(select r->'routine'->>'id' from d_routine),'expectedRevision',p_revision,
      'title','Resume brief','instruction','Summarize priorities.','schedule',jsonb_build_object('kind','daily','hour',9,'minute',30),
      'timezone','Asia/Ho_Chi_Minh','enabled',p_enabled,'notifications',true))
$$;
select pg_temp.reconcile2();
create temp table d_armed as select occurrence_at_ms,definition_revision from atum_private.agent_job_arms
  where job_id=current_setting('d.job') and state='armed';
select is((select count(*) from d_armed),1::bigint,'the routine is armed once');
select pg_temp.routine_enabled(false,'38500000-0000-4000-8000-000000000002',1);
select pg_temp.reconcile2();
select is((select count(*) from atum_private.agent_job_arms where job_id=current_setting('d.job') and state='armed'),0::bigint,
  'pausing cancels the arm');
select lives_ok($q$select pg_temp.routine_enabled(true,'38500000-0000-4000-8000-000000000003',2)$q$,'resume is accepted');
select lives_ok($q$select pg_temp.reconcile2()$q$,'reconcile after resume does not collide with the cancelled arm');
select is((select count(*) from atum_private.agent_job_arms a join d_armed d using(occurrence_at_ms)
  where a.job_id=current_setting('d.job') and a.state='armed'),1::bigint,'resume re-arms the same next instant exactly once');

-- E. Run now: the manual arm supersedes the scheduled arm (cancelled); claiming the manual
-- occurrence restores the scheduled instant, which must re-arm instead of colliding.
update atum_private.agent_sweep_state set next_due_at=clock_timestamp()+interval '6 hours' where agent=current_setting('f.agent')::uuid;
select atum.matrix_agent_routine_mutate(current_setting('f.owner')::uuid,
  (select id from atum.assistants where principal=current_setting('f.agent')::uuid),jsonb_build_object(
    'operation','run','requestId','38500000-0000-4000-8000-000000000004',
    'routineId',(select r->'routine'->>'id' from d_routine),'expectedRevision',3));
select pg_temp.reconcile2();
create temp table e_fire as select pg_temp.fire() r;
select is((select r#>>'{fire,arm,nextTrigger}' from e_fire),'manual','Run now is claimable as a manual arm');
create temp table e_scheduled as select occurrence_at_ms from atum_private.agent_job_arms
  where job_id=current_setting('d.job') and trigger_kind='scheduled' and state='cancelled' order by updated_at desc limit 1;
select lives_ok($q$select atum.cloud_controller_occurrence('16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
  jsonb_build_object('operation','claim','executorId',current_setting('f.executor'),'protocol',3,
    'leaseToken',(select r->>'leaseToken' from fl),'scheduleId',current_setting('d.job'),
    'occurrenceAt',(select (r#>>'{fire,arm,occurrenceAt}')::bigint from e_fire),
    'definitionDigest',(select r#>>'{fire,definitionDigest}' from e_fire),'catchupWindowMs',120000,'roomId','!jobs:test'))$q$,
  'claiming the manual occurrence restores the scheduled arm without a key collision');
select is((select count(*) from atum_private.agent_job_arms a join e_scheduled e using(occurrence_at_ms)
  where a.job_id=current_setting('d.job') and a.trigger_kind='scheduled' and a.state='armed'),1::bigint,
  'the scheduled instant Run now preserved is armed again exactly once');
select * from finish();
rollback;
