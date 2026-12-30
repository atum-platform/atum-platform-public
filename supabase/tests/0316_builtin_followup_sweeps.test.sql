begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(101);
\ir ../../scripts/cloud-file-test-fixture.sql

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text; v_detail text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text,v_detail=pg_exception_detail;
  return v_state||':'||v_msg||coalesce(':'||nullif(v_detail,''),'');
end $$;

create function pg_temp.activity(p_event text default '$sweep-owner:authority.test')
returns jsonb language sql as $$
  select jsonb_build_object('lastOwnerEvent',jsonb_build_object('eventId',p_event,
      'at',floor(extract(epoch from transaction_timestamp()-interval '12 minutes')*1000)::bigint),
    'lastDialogueAt',floor(extract(epoch from transaction_timestamp()-interval '11 minutes')*1000)::bigint,
    'busy',false,'pendingWork',false,'pendingApproval',false,'typing',false)
$$;

create function pg_temp.cloud_sweep(p_input jsonb) returns jsonb language sql security definer as $$
  select atum.cloud_controller_agent_sweep('16100000-0000-4000-8000-000000000001',repeat('c',64),
    current_setting('f.executor')::uuid,p_input)
$$;
-- Exercise the same service-role boundary as Shell/controller RPCs. Only this
-- temporary test adapter changes identity; product functions remain untouched.
alter function pg_temp.cloud_sweep(jsonb) owner to service_role;


create function pg_temp.cloud_claim(p_request uuid,p_event text default '$sweep-owner:authority.test')
returns jsonb language sql as $$
  select pg_temp.cloud_sweep(jsonb_build_object('profile','atum.agent-sweep/1','operation','claim',
    'requestId',p_request,'leaseToken',(select r->>'leaseToken' from fl),'activity',pg_temp.activity(p_event)))
$$;

create function pg_temp.cloud_dispatch(p_occurrence uuid,p_event text default '$sweep-owner:authority.test')
returns jsonb language sql as $$
  select pg_temp.cloud_sweep(jsonb_build_object('profile','atum.agent-sweep/1','operation','dispatch',
    'occurrenceId',p_occurrence,'leaseToken',(select r->>'leaseToken' from fl),'activity',pg_temp.activity(p_event)))
$$;

create function pg_temp.cloud_take() returns jsonb language sql as $$
  select atum.cloud_controller_agent('16100000-0000-4000-8000-000000000001',repeat('c',64),
    current_setting('f.executor')::uuid,jsonb_build_object('executorId',current_setting('f.executor'),
      'operation','take','leaseToken',(select r->>'leaseToken' from fl)))
$$;

create function pg_temp.cloud_outbox() returns jsonb language sql as $$
  select atum.cloud_controller_agent('16100000-0000-4000-8000-000000000001',repeat('c',64),
    current_setting('f.executor')::uuid,jsonb_build_object('executorId',current_setting('f.executor'),
      'operation','outbox','leaseToken',(select r->>'leaseToken' from fl)))
$$;

create function pg_temp.stage_offer(p_occurrence uuid,p_seq bigint,p_outbox uuid,p_body text)
returns jsonb language sql as $$
  select atum.cloud_controller_agent('16100000-0000-4000-8000-000000000001',repeat('c',64),
    current_setting('f.executor')::uuid,jsonb_build_object('executorId',current_setting('f.executor'),
      'operation','commit','seq',p_seq,'leaseToken',(select r->>'leaseToken' from fl),
      'leaseGeneration',(select generation from atum_private.cloud_lease_generations
        where agent=current_setting('f.agent')::uuid),'occurrenceId',p_occurrence,'outcome','answered',
      'usage',jsonb_build_object('computeSeconds',1),'expectedGeneration',coalesce((select generation
        from atum_private.cloud_agent_home where agent_principal=current_setting('f.agent')::uuid),0),
      'outbox',jsonb_build_object('outboxId',p_outbox,'kind','answer','bodySha256',p_body,
        'bodyKey','v1/'||current_setting('f.owner')||'/'||current_setting('f.agent')||'/outbox/'||p_outbox::text)))
$$;

create function pg_temp.settle_offer(p_occurrence uuid,p_seq bigint,p_outbox uuid,p_body text,p_finding text,p_fp text,
  p_urgency text default 'normal')
returns jsonb language sql as $$
  select pg_temp.cloud_sweep(jsonb_build_object('profile','atum.agent-sweep/1','operation','settle',
    'occurrenceId',p_occurrence,'leaseToken',(select r->>'leaseToken' from fl),'resultFingerprint',p_fp,
    'usage',jsonb_build_object('computeSeconds',7,'modelAttempts',1,'inputTokens',2000,'outputTokens',50,
      'modelMicroProtons',100),
    'scan',jsonb_build_object('digest',repeat('d',64),'watermarks',jsonb_build_object(
      'googleMail','mail-1','googleCalendar',null,'atumChats','chat-1','conversation','event-1','memory','memory-1'),
      'sources',jsonb_build_array(jsonb_build_object('source','google_mail','status','ok'),
        jsonb_build_object('source','atum_chats','status','ok'),
        jsonb_build_object('source','conversation','status','ok'),jsonb_build_object('source','memory','status','ok'))),
    'ownerEventWatermark',pg_temp.activity()->'lastOwnerEvent','commit',jsonb_build_object('kind','cloud',
      'queueSeq',p_seq,'expectedHomeGeneration',coalesce((select generation from atum_private.cloud_agent_home
        where agent_principal=current_setting('f.agent')::uuid),0)),
    'outcome','answered','disposition','offer','urgency',p_urgency,'findingHashes',jsonb_build_array(p_finding),
    'outbox',jsonb_build_object('outboxId',p_outbox,'bodySha256',p_body)))
$$;

-- Finish the fixture's ordinary foreground turn; sweeps never displace it.
select atum.cloud_controller_invocation('16100000-0000-4000-8000-000000000001',jsonb_build_object(
  'operation','complete','executorId',current_setting('f.executor'),'protocol',3,'admission','automatic',
  'leaseToken',(select r->>'leaseToken' from fl),'roomId','!files:test','eventId','$files',
  'requestHash',repeat('a',64),'senderDevice','OWNER','invocationId',current_setting('f.invocation'),
  'outcome','answered','usage',jsonb_build_object('computeSeconds',1)));
update ledger.cloud_trial_grants set compute_total=10000
  where owner=current_setting('f.owner')::uuid;

select set_config('s.assistant',(select id::text from atum.assistants
  where owner_principal=current_setting('f.owner')::uuid and principal=current_setting('f.agent')::uuid),true);
select atum_private.canonical_room_record(current_setting('f.owner')::uuid,null,
  current_setting('f.agent')::uuid,'!sweep:authority.test');
select set_config('s.owner_zone',(select name from pg_timezone_names
  where extract(hour from clock_timestamp() at time zone name)::integer between 10 and 18
  order by (name like 'Etc/%') desc,name limit 1),true);
select atum.owner_time_zone_report(current_setting('f.owner')::uuid,current_setting('s.owner_zone'));
select is(atum.matrix_agent_sweep_setting_read(current_setting('f.owner')::uuid,
  current_setting('s.assistant')::uuid)->>'activeForOwner','false',
  'setting snapshot keeps legacy nudges active while rollout policy is off');
update atum_private.agent_sweep_policy set mode='all',managed_call_ceiling_micro_protons=100,
  google_call_ceiling_micro_protons=200;
delete from atum_private.agent_sweep_state where agent=current_setting('f.agent')::uuid;
select is(pg_temp.cloud_claim(gen_random_uuid())->>'reason','not_due',
  'cloud claim lazily ensures sweep state when assistant creation ordering missed the trigger');
select ok(exists(select 1 from atum_private.agent_sweep_state where agent=current_setting('f.agent')::uuid),
  'lazy cloud ensure persists the default-enabled state');
update atum_private.agent_sweep_state set next_due_at=clock_timestamp()-interval '1 second'
  where agent=current_setting('f.agent')::uuid;

-- Private state and service-only capabilities.
select ok(has_function_privilege('service_role','atum.matrix_agent_sweep_setting_read(uuid,uuid)','EXECUTE')
  and not has_function_privilege('authenticated','atum.matrix_agent_sweep_setting_read(uuid,uuid)','EXECUTE')
  and has_function_privilege('service_role','atum.cloud_controller_agent_sweep(uuid,text,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('anon','atum.cloud_controller_agent_sweep(uuid,text,uuid,jsonb)','EXECUTE')
  and has_function_privilege('ledger_service','atum.cloud_model_grant_check(text,uuid,text)','EXECUTE')
  and not has_function_privilege('service_role','atum.cloud_model_grant_check(text,uuid,text)','EXECUTE'),
  'sweep RPCs stay service-only and the model grant check stays gateway-only');
select ok(has_function_privilege('service_role','atum.agent_sweep_pending_publications(integer)','EXECUTE')
  and not has_function_privilege('authenticated','atum.agent_sweep_pending_publications(integer)','EXECUTE')
  and not has_function_privilege('anon','atum.agent_sweep_pending_publications(integer)','EXECUTE'),
  'sweep-only publication recovery enumeration is service-only');
select ok(not has_table_privilege('service_role','atum_private.agent_sweep_state','SELECT')
  and not has_table_privilege('authenticated','atum_private.agent_sweep_findings','SELECT')
  and not has_table_privilege('anon','atum_private.agent_sweep_policy','SELECT'),
  'private sweep tables have explicit ACL denial in addition to RLS');
select ok((select relrowsecurity from pg_class where oid='atum_private.agent_sweep_state'::regclass)
  and (select relrowsecurity from pg_class where oid='atum_private.agent_sweep_findings'::regclass),
  'state and finding tables retain RLS');

-- Existing/new default true, CAS, replay, conflict and false-preserving ensure.
select is(atum.matrix_agent_sweep_setting_read(current_setting('f.owner')::uuid,
  current_setting('s.assistant')::uuid)->>'enabled','true','existing personal agents default enabled');
select is(atum.matrix_agent_sweep_setting_read(current_setting('f.owner')::uuid,
  current_setting('s.assistant')::uuid)->>'activeForOwner','true',
  'setting snapshot marks all-policy sweeps active for this owner');
select is((select settings_revision::text||':'||enabled from atum_private.agent_sweep_state
  where agent=current_setting('f.agent')::uuid),'1:true','backfill/activation starts at revision one');
select set_config('s.off_request',gen_random_uuid()::text,true);
create temporary table setting_off on commit drop as select atum.matrix_agent_sweep_setting_mutate(
  current_setting('f.owner')::uuid,current_setting('s.assistant')::uuid,jsonb_build_object(
    'profile','atum.agent-sweep-setting/1','requestId',current_setting('s.off_request'),'expectedRevision',1,'enabled',false)) r;
select is((select (r->>'enabled')||':'||(r->>'revision') from setting_off),'false:2','owner CAS disables and advances revision');
select is(atum.matrix_agent_sweep_setting_mutate(current_setting('f.owner')::uuid,current_setting('s.assistant')::uuid,
  jsonb_build_object('profile','atum.agent-sweep-setting/1','requestId',current_setting('s.off_request'),
    'expectedRevision',1,'enabled',false))::text,(select r::text from setting_off),'same setting body replays exactly');
select is(pg_temp.err(format($sql$select atum.matrix_agent_sweep_setting_mutate(%L,%L,%L::jsonb)$sql$,
  current_setting('f.owner'),current_setting('s.assistant'),jsonb_build_object('profile','atum.agent-sweep-setting/1',
    'requestId',current_setting('s.off_request'),'expectedRevision',1,'enabled',true)::text)),
  'PT409:matrix_conflict:request_conflict','changed body under a setting request ID conflicts');
select is((atum.matrix_agent_sweep_setting_mutate(current_setting('f.owner')::uuid,current_setting('s.assistant')::uuid,
  jsonb_build_object('profile','atum.agent-sweep-setting/1','requestId',gen_random_uuid(),'expectedRevision',1,'enabled',true))
  #>>'{current,enabled}'),'false','stale revision returns the current snapshot');
select is((atum_private.agent_sweep_ensure(current_setting('f.owner')::uuid,current_setting('s.assistant')::uuid)).enabled,
  false,'lazy ensure never overwrites an existing false');
select set_config('s.on_request',gen_random_uuid()::text,true);
select is(atum.matrix_agent_sweep_setting_mutate(current_setting('f.owner')::uuid,current_setting('s.assistant')::uuid,
  jsonb_build_object('profile','atum.agent-sweep-setting/1','requestId',current_setting('s.on_request'),
    'expectedRevision',2,'enabled',true))->>'revision','3','re-enable advances once');
select ok((select next_due_at between clock_timestamp()+interval '9 minutes 55 seconds'
    and clock_timestamp()+interval '10 minutes 5 seconds' from atum_private.agent_sweep_state
    where agent=current_setting('f.agent')::uuid),
  're-enable schedules the next opportunity ten minutes ahead');
update atum_private.agent_sweep_state set next_due_at=clock_timestamp()-interval '1 second',
  next_judgment_at=clock_timestamp()+interval '4 hours' where agent=current_setting('f.agent')::uuid;
create temporary table backoff_source_poll on commit drop as
  select pg_temp.cloud_claim(gen_random_uuid()) r;
select is((select r->>'decision' from backoff_source_poll),'claimed',
  'silent-streak judgment backoff still admits the bounded source poll');
select ok((select next_judgment_at>clock_timestamp() from atum_private.agent_sweep_state
    where agent=current_setting('f.agent')::uuid),
  'source-poll admission preserves the authoritative model-judgment backoff');
update atum_private.cloud_agent_queue set state='dropped',terminal_reason='test_reset'
  where occurrence_id=(select (r->>'occurrenceId')::uuid from backoff_source_poll);
update atum_private.cloud_occurrences set state='skipped',skip_reason='missed',lease_token=null,
  expires_at=least(expires_at,clock_timestamp())
  where id=(select (r->>'occurrenceId')::uuid from backoff_source_poll);
update atum_private.agent_sweep_state set active_occurrence=null,next_judgment_at=null
  where agent=current_setting('f.agent')::uuid;

-- One derived claim, queue, strict dispatch and bounded cloud grant.
update atum_private.agent_sweep_state set next_due_at=clock_timestamp()-interval '1 second'
  where agent=current_setting('f.agent')::uuid;
select set_config('s.claim1',gen_random_uuid()::text,true);
create temporary table claim1 on commit drop as select pg_temp.cloud_claim(current_setting('s.claim1')::uuid) r;
select is((select r->>'decision' from claim1),'claimed','a due idle cloud home claims one system occurrence');
select is((select kind||':'||execution_home||':'||schedule_id from atum_private.cloud_occurrences
  where id=(select (r->>'occurrenceId')::uuid from claim1)),'followup_sweep:cloud:sys_followup_sweep_v1',
  'kind, home and reserved schedule namespace are server-derived');
select is((select count(*) from atum_private.cloud_agent_queue where occurrence_id=(select (r->>'occurrenceId')::uuid from claim1)),
  1::bigint,'cloud work is queued only after idle claim');
select is(pg_temp.cloud_claim(current_setting('s.claim1')::uuid)->>'occurrenceId',
  (select r->>'occurrenceId' from claim1),'same cloud claim body returns the same occurrence');
select is(pg_temp.err(format($sql$select pg_temp.cloud_sweep(%L::jsonb)$sql$,
  (jsonb_build_object('profile','atum.agent-sweep/1','operation','claim','requestId',current_setting('s.claim1'),
    'leaseToken',(select r->>'leaseToken' from fl),'activity',pg_temp.activity())||jsonb_build_object('roomId','!forged:test'))::text)),
  'P0001:matrix_invalid:invalid','claim cannot inject a room');
select is(pg_temp.err(format($sql$select atum.cloud_controller_occurrence(%L,%L,%L,%L::jsonb)$sql$,
  '16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor'),
  jsonb_build_object('operation','claim','executorId',current_setting('f.executor'),'protocol',3,
    'leaseToken',(select r->>'leaseToken' from fl),'scheduleId','sys_followup_sweep_v1',
    'occurrenceAt',floor(extract(epoch from clock_timestamp())*1000)::bigint,'definitionDigest',repeat('a',64),
    'catchupWindowMs',120000,'roomId','!sweep:authority.test')::text)),
  'P0001:matrix_invalid:invalid','generic occurrences cannot forge the system sweep namespace');
select is(pg_temp.cloud_dispatch((select (r->>'occurrenceId')::uuid from claim1))->>'decision','defer',
  'dispatch waits until the claimed queue item is taken');
create temporary table take1 on commit drop as select pg_temp.cloud_take() r;
select is((select r#>>'{item,occurrenceId}' from take1),(select r->>'occurrenceId' from claim1),
  'the ordinary cloud queue takes the sweep occurrence');
create temporary table dispatch1 on commit drop as select pg_temp.cloud_dispatch(
  (select (r->>'occurrenceId')::uuid from claim1)) r;
select is((select r->>'decision' from dispatch1),'dispatched','funded dispatch enters the shared occurrence ledger');
select is((select r#>>'{authorization,kind}' from dispatch1),'cloud','cloud dispatch is a tagged authorization');
select is((select (r#>>'{authorization,grant,kind}')||':'||(r#>>'{authorization,grant,alias}')||':'||
  (r#>>'{authorization,grant,contextBudget}')||':'||(r#>>'{authorization,grant,outputBudget}') from dispatch1),
  'managed:nguyet-thuc:8000:1000','the everyday classifier grant is bounded and model-pinned');
select is((select (r#>>'{authorization,budget,computeSeconds}')||':'||(r#>>'{authorization,budget,ceilingMicroProtons}') from dispatch1),
  '120:100','the cloud reservation uses the sweep call ceiling, not an ordinary turn ceiling');
select is((select checks_held::text||':'||models_held||':'||model_micro_protons_held
  from atum_private.agent_sweep_state where agent=current_setting('f.agent')::uuid),'1:1:100',
  'source/model/money holds are recorded before provider work');
select is((atum.cloud_model_grant_check(encode(extensions.digest((select r#>>'{authorization,grant,token}' from dispatch1),
  'sha256'),'hex'),'16100000-0000-4000-8000-000000000001',repeat('c',64))->>'kind'),'managed',
  'the provider grant check retains the sweep task tag and fences');
select is(pg_temp.cloud_dispatch((select (r->>'occurrenceId')::uuid from claim1))->>'decision','defer',
  'duplicate dispatch never mints a second provider attempt');
select is((select count(*) from atum_private.cloud_model_grants where invocation=(select (r->>'occurrenceId')::uuid from claim1)),
  1::bigint,'one occurrence has one provider grant');

-- Sealed outbox staging, atomic offer settlement, replay and publication receipts.
select atum.cloud_admission_model_reserve((select (r#>>'{authorization,budget,reservationId}')::uuid from dispatch1),
  'classifier','nguyet-thuc',100);
select set_config('s.outbox1',gen_random_uuid()::text,true);
select set_config('s.body1',repeat('1',64),true);
select set_config('s.finding',repeat('f',64),true);
select ok(pg_temp.stage_offer((select (r->>'occurrenceId')::uuid from claim1),
  (select (r#>>'{item,seq}')::bigint from take1),current_setting('s.outbox1')::uuid,current_setting('s.body1')) ? 'transactionId',
  'agent-home 1.8 stages one sealed sweep outbox without completing it');
select is((select state from atum_private.cloud_occurrences where id=(select (r->>'occurrenceId')::uuid from claim1)),
  'dispatched','staging cannot strand the queue by completing early');
select is((select count(*) from jsonb_array_elements(pg_temp.cloud_outbox()->'rows') row_value
  where row_value->>'outboxId'=current_setting('s.outbox1')),0::bigint,
  'publisher recovery cannot claim a committed cloud sweep before settlement');
select is(pg_temp.err(format($sql$select atum.cloud_controller_agent(%L,%L,%L,%L::jsonb)$sql$,
  '16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor'),
  jsonb_build_object('executorId',current_setting('f.executor'),'operation','published',
    'outboxId',current_setting('s.outbox1'),'publishedEvent','$too-early:authority.test')::text)),
  'PT409:matrix_conflict:wrong_state','direct cloud publication acknowledgement is also settlement-gated');
create temporary table settled1 on commit drop as select pg_temp.settle_offer(
  (select (r->>'occurrenceId')::uuid from claim1),(select (r#>>'{item,seq}')::bigint from take1),
  current_setting('s.outbox1')::uuid,current_setting('s.body1'),current_setting('s.finding'),repeat('2',64)) r;
select is((select (r->>'state')||':'||(r->>'disposition')||':'||(r#>>'{publication,state}') from settled1),
  'settled:offer:admitted','offer settlement atomically admits the sealed existing outbox');
select is((select state||':'||sweep_terminal_disposition||':'||outcome from atum_private.cloud_occurrences
  where id=(select (r->>'occurrenceId')::uuid from claim1)),'completed:offer:answered',
  'the occurrence records honest answered offer completion');
select is((select state from atum.cloud_admission_reservations
  where id=(select (r#>>'{authorization,budget,reservationId}')::uuid from dispatch1)),'settled',
  'sweep settlement uses the existing admission settler');
select is((select checks_held::text||':'||checks_used||':'||models_held||':'||models_used||':'||offers_used
  from atum_private.agent_sweep_state where agent=current_setting('f.agent')::uuid),'0:1:0:1:1',
  'settlement releases holds and charges one check, model attempt and offer');
select is((select state from atum_private.agent_sweep_findings where owner=current_setting('f.owner')::uuid
  and finding_hash=current_setting('s.finding')),'pending','owner-scoped finding is reserved with publication');
select is((select count(*) from jsonb_array_elements(pg_temp.cloud_outbox()->'rows') row_value
  where row_value->>'outboxId'=current_setting('s.outbox1')),1::bigint,
  'completed offer settlement releases the committed cloud outbox to recovery');
select is(pg_temp.settle_offer((select (r->>'occurrenceId')::uuid from claim1),
  (select (r#>>'{item,seq}')::bigint from take1),current_setting('s.outbox1')::uuid,current_setting('s.body1'),
  current_setting('s.finding'),repeat('2',64))::text,(select r::text from settled1),
  'identical settlement returns the stored receipt');
select is(pg_temp.err(format($sql$select pg_temp.settle_offer(%L,%s,%L,%L,%L,%L)$sql$,
  (select r->>'occurrenceId' from claim1),(select r#>>'{item,seq}' from take1),current_setting('s.outbox1'),
  current_setting('s.body1'),current_setting('s.finding'),repeat('3',64))),
  'PT409:matrix_conflict:settlement_conflict','changed settlement under the occurrence conflicts');
select is(pg_temp.stage_offer((select (r->>'occurrenceId')::uuid from claim1),
  (select (r#>>'{item,seq}')::bigint from take1),current_setting('s.outbox1')::uuid,
  current_setting('s.body1'))::text,
  (select jsonb_build_object('transactionId',transaction_id,'homeGeneration',home_generation)::text
    from atum_private.cloud_agent_outbox where outbox_id=current_setting('s.outbox1')::uuid),
  'exact staging replay after settlement returns the original receipt');
select is(pg_temp.err(format($sql$select pg_temp.stage_offer(%L,%s,%L,%L)$sql$,
  (select r->>'occurrenceId' from claim1),(select r#>>'{item,seq}' from take1),gen_random_uuid(),
  current_setting('s.body1'))),'PT409:matrix_conflict:wrong_state',
  'a staging replay with different arguments still conflicts after settlement');
select atum.cloud_controller_agent('16100000-0000-4000-8000-000000000001',repeat('c',64),
  current_setting('f.executor')::uuid,jsonb_build_object('executorId',current_setting('f.executor'),
    'operation','published','outboxId',current_setting('s.outbox1'),'publishedEvent','$sweep-offer:authority.test'));
select is((select state||':'||published_event from atum_private.agent_sweep_findings
  where owner=current_setting('f.owner')::uuid and finding_hash=current_setting('s.finding')),
  'sent:$sweep-offer:authority.test','existing publication receipt marks finding sent exactly once');

-- Same finding across another run is suppressed to true silence and the staged outbox is removed.
update atum_private.agent_sweep_state set next_due_at=clock_timestamp()-interval '1 second'
  where agent=current_setting('f.agent')::uuid;
create temporary table claim2 on commit drop as select pg_temp.cloud_claim(gen_random_uuid()) r;
create temporary table take2 on commit drop as select pg_temp.cloud_take() r;
create temporary table dispatch2 on commit drop as select pg_temp.cloud_dispatch(
  (select (r->>'occurrenceId')::uuid from claim2)) r;
select atum.cloud_admission_model_reserve((select (r#>>'{authorization,budget,reservationId}')::uuid from dispatch2),
  'classifier','nguyet-thuc',100);
select set_config('s.outbox2',gen_random_uuid()::text,true);
select pg_temp.stage_offer((select (r->>'occurrenceId')::uuid from claim2),
  (select (r#>>'{item,seq}')::bigint from take2),current_setting('s.outbox2')::uuid,repeat('4',64));
create temporary table settled2 on commit drop as select pg_temp.settle_offer(
  (select (r->>'occurrenceId')::uuid from claim2),(select (r#>>'{item,seq}')::bigint from take2),
  current_setting('s.outbox2')::uuid,repeat('4',64),current_setting('s.finding'),repeat('5',64)) r;
select is((select (r->>'disposition')||':'||(r#>>'{publication,state}') from settled2),'silent:none',
  'a duplicate owner finding becomes silent before publication admission');
select is((select count(*) from atum_private.cloud_agent_outbox where outbox_id=current_setting('s.outbox2')::uuid),
  0::bigint,'suppressed cloud outbox is not recoverable as a status or second offer');
select is((select delivery_disposition from atum_private.cloud_occurrences
  where id=(select (r->>'occurrenceId')::uuid from claim2)),'silent','suppressed answered work uses existing silent semantics');

-- Urgent harm-before-morning offers are independent of the nonurgent cap.
update atum_private.agent_sweep_state set next_due_at=clock_timestamp()-interval '1 second',offers_used=2
  where agent=current_setting('f.agent')::uuid;
create temporary table urgent_claim on commit drop as select pg_temp.cloud_claim(gen_random_uuid()) r;
create temporary table urgent_take on commit drop as select pg_temp.cloud_take() r;
create temporary table urgent_dispatch on commit drop as select pg_temp.cloud_dispatch(
  (select (r->>'occurrenceId')::uuid from urgent_claim)) r;
select atum.cloud_admission_model_reserve((select (r#>>'{authorization,budget,reservationId}')::uuid from urgent_dispatch),
  'classifier','nguyet-thuc',100);
select set_config('s.urgent_outbox',gen_random_uuid()::text,true);
select pg_temp.stage_offer((select (r->>'occurrenceId')::uuid from urgent_claim),
  (select (r#>>'{item,seq}')::bigint from urgent_take),current_setting('s.urgent_outbox')::uuid,repeat('6',64));
create temporary table urgent_settled on commit drop as select pg_temp.settle_offer(
  (select (r->>'occurrenceId')::uuid from urgent_claim),(select (r#>>'{item,seq}')::bigint from urgent_take),
  current_setting('s.urgent_outbox')::uuid,repeat('6',64),repeat('e',64),repeat('7',64),
  'harm_before_morning') r;
select is((select (r->>'disposition')||':'||(r#>>'{publication,state}') from urgent_settled),'offer:admitted',
  'urgent offers are not blocked by an exhausted nonurgent cap');
select is((select offers_used from atum_private.agent_sweep_state where agent=current_setting('f.agent')::uuid),
  2,'urgent offers do not consume the nonurgent counter');
select atum.cloud_controller_agent('16100000-0000-4000-8000-000000000001',repeat('c',64),
  current_setting('f.executor')::uuid,jsonb_build_object('executorId',current_setting('f.executor'),
    'operation','published','outboxId',current_setting('s.urgent_outbox'),
    'publishedEvent','$urgent-sweep-offer:authority.test'));

-- Disable is serialized with a claimed occurrence; no future dispatch survives it.
update atum_private.agent_sweep_state set next_due_at=clock_timestamp()-interval '1 second'
  where agent=current_setting('f.agent')::uuid;
create temporary table claim3 on commit drop as select pg_temp.cloud_claim(gen_random_uuid()) r;
select is(atum.matrix_agent_sweep_setting_mutate(current_setting('f.owner')::uuid,current_setting('s.assistant')::uuid,
  jsonb_build_object('profile','atum.agent-sweep-setting/1','requestId',gen_random_uuid(),'expectedRevision',3,
    'enabled',false))->>'enabled','false','disable is acknowledged by server truth');
select is((select state||':'||skip_reason from atum_private.cloud_occurrences
  where id=(select (r->>'occurrenceId')::uuid from claim3)),'skipped:revoked','disable cancels undispatched sweep work');
select is((select state||':'||terminal_reason from atum_private.cloud_agent_queue
  where occurrence_id=(select (r->>'occurrenceId')::uuid from claim3)),'dropped:disabled','disable drops the queued sweep only');
select is(pg_temp.cloud_dispatch((select (r->>'occurrenceId')::uuid from claim3))->>'decision','defer',
  'a disabled claimed occurrence cannot dispatch');
create temporary table disabled_claim on commit drop as select pg_temp.cloud_claim(gen_random_uuid()) r;
select is((select r->>'reason' from disabled_claim),'disabled','disabled state refuses a fresh claim');
select ok((select (r->>'notBefore')::bigint between
    floor(extract(epoch from clock_timestamp()+interval '9 minutes 55 seconds')*1000)::bigint and
    floor(extract(epoch from clock_timestamp()+interval '10 minutes 5 seconds')*1000)::bigint from disabled_claim),
  'disabled claim notBefore matches the ten-minute re-enable opportunity');
select is((atum_private.agent_sweep_ensure(current_setting('f.owner')::uuid,current_setting('s.assistant')::uuid)).enabled,
  false,'false survives a later ensure/home reconciliation');
select is(atum.matrix_agent_sweep_setting_mutate(current_setting('f.owner')::uuid,current_setting('s.assistant')::uuid,
  jsonb_build_object('profile','atum.agent-sweep-setting/1','requestId',gen_random_uuid(),'expectedRevision',4,
    'enabled',true))->>'revision','5','re-enable schedules one future opportunity without replay');

-- Missing/travelled zones, cap refusal and owner isolation.
delete from atum_private.owner_time_zones where owner=current_setting('f.owner')::uuid;
update atum_private.agent_sweep_state set next_due_at=clock_timestamp()-interval '1 second'
  where agent=current_setting('f.agent')::uuid;
select is(pg_temp.cloud_claim(gen_random_uuid())->>'reason','missing_time_zone','missing owner zone fails closed');
select atum.owner_time_zone_report(current_setting('f.owner')::uuid,'America/New_York');
update atum_private.agent_sweep_state set next_due_at=clock_timestamp()-interval '1 second',checks_used=12,
  budget_day=(clock_timestamp() at time zone 'America/New_York')::date,budget_zone='America/New_York',
  daily_call_ceiling_micro_protons=100 where agent=current_setting('f.agent')::uuid;
create temporary table cap_claim on commit drop as select pg_temp.cloud_claim(gen_random_uuid()) r;
create temporary table cap_take on commit drop as select pg_temp.cloud_take() r;
select is(pg_temp.cloud_dispatch((select (r->>'occurrenceId')::uuid from cap_claim))->>'reason','cap_exhausted',
  'held plus used source cap refuses before model work');
select is((select count(*) from atum.cloud_admission_reservations where idempotency_key=
  'sweep:'||(select r->>'occurrenceId' from cap_claim)),0::bigint,'cap refusal starts no trial or reservation');
select is(pg_temp.err(format('select atum.matrix_agent_sweep_setting_read(%L,%L)',gen_random_uuid(),
  current_setting('s.assistant'))),'P0001:matrix_denied','another owner cannot read the switch');
select ok((select enabled and settings_revision=5 and budget_zone='America/New_York'
  from atum_private.agent_sweep_state where agent=current_setting('f.agent')::uuid),
  'travel rescheduling preserves opt-in revision and carried budget zone state');
select atum.owner_time_zone_report(current_setting('f.owner')::uuid,current_setting('s.owner_zone'));

-- Admission expiry before crash recovery: 0217 already settled under expiry:<reservation>, so
-- recovery must not settle again and must finish occurrence/queue/state cleanup.
update atum_private.agent_sweep_state set checks_used=0,models_used=0,offers_used=0,checks_held=0,
  models_held=0,offers_held=0,model_micro_protons_held=0,model_micro_protons_used=0,silent_streak=0,
  next_judgment_at=null,budget_day=null,budget_zone=null,daily_call_ceiling_micro_protons=null,
  next_due_at=clock_timestamp()-interval '1 second' where agent=current_setting('f.agent')::uuid;
create temporary table expiry_claim on commit drop as select pg_temp.cloud_claim(gen_random_uuid()) r;
select is((select r->>'decision' from expiry_claim),'claimed','a clean claim starts the expiry-recovery scenario');
create temporary table expiry_take on commit drop as select pg_temp.cloud_take() r;
create temporary table expiry_dispatch on commit drop as select pg_temp.cloud_dispatch(
  (select (r->>'occurrenceId')::uuid from expiry_claim)) r;
select atum.cloud_admission_model_reserve((select (r#>>'{authorization,budget,reservationId}')::uuid
  from expiry_dispatch),'classifier','nguyet-thuc',100);
update atum.cloud_admission_reservations set expires_at=clock_timestamp()-interval '1 second'
  where id=(select (r#>>'{authorization,budget,reservationId}')::uuid from expiry_dispatch);
select is(atum.cloud_admission_expire(100),1,'the admission deadline settles the reservation under its expiry key');
select is((select state||':'||settlement_key from atum.cloud_admission_reservations
  where id=(select (r#>>'{authorization,budget,reservationId}')::uuid from expiry_dispatch)),
  'settled:expiry:'||(select r#>>'{authorization,budget,reservationId}' from expiry_dispatch),
  'the reservation records 0217''s expiry settlement before sweep recovery runs');
update atum_private.cloud_occurrences set expires_at=clock_timestamp()-interval '1 second'
  where id=(select (r->>'occurrenceId')::uuid from expiry_claim);
select is(pg_temp.err(format('select pg_temp.cloud_claim(%L)',gen_random_uuid())),'no error',
  'sweep recovery recognises an admission already settled by expiry');
select is((select state||':'||outcome from atum_private.cloud_occurrences
  where id=(select (r->>'occurrenceId')::uuid from expiry_claim)),'completed:uncertain',
  'expiry recovery completes the stranded occurrence without a second settlement');
select ok((select active_occurrence is null from atum_private.agent_sweep_state
  where agent=current_setting('f.agent')::uuid),
  'expiry recovery clears the active occurrence after cleanup');
select is((select state||':'||terminal_reason from atum_private.cloud_agent_queue
  where occurrence_id=(select (r->>'occurrenceId')::uuid from expiry_claim)),'done:uncertain',
  'expiry recovery also closes the stranded queue row');

-- A newly activated personal assistant gets true without creating a routine row.
select set_config('s.new_agent',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('s.new_agent')::uuid,'agent');
insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user,app_id)
  values(current_setting('f.owner')::uuid,current_setting('s.new_agent')::uuid,'https://sweep-new.test/',
    'sweep-new','@sweep-new:authority.test',null);
insert into atum.assistants(owner_principal,principal,identity_id,display_name,is_default)
  values(current_setting('f.owner')::uuid,current_setting('s.new_agent')::uuid,gen_random_uuid(),'Sweep New',false);
select ok((select enabled and settings_revision=1 from atum_private.agent_sweep_state
  where agent=current_setting('s.new_agent')::uuid),'new personal agents default enabled');
select is((select count(*) from atum_private.agent_routines where agent=current_setting('s.new_agent')::uuid),
  0::bigint,'built-in sweep creates no hidden agent routine');
select ok(not exists(select 1 from atum_private.agent_sweep_state s join atum.matrix_agents m
  on m.owner=s.owner and m.principal=s.agent where m.app_id is not null),
  'official/app service principals are excluded from personal sweep state');

-- Native Mac claim/dispatch/silent settlement: signed current-home authority, no cloud reserve.
-- The travel/cap scenario above deliberately switches to America/New_York. Restore
-- the fixture's dynamically selected daytime zone so this normal-offer proof is
-- independent of the UTC hour at which the native harness runs.
select atum.owner_time_zone_report(current_setting('f.owner')::uuid,current_setting('s.owner_zone'));
select atum.matrix_human_user_record(current_setting('f.owner')::uuid,'https://authority.test/',
  '01JDRVCMPNXQ7R8S9T0V2W3X4Y','@owner:authority.test');
select set_config('s.mac_executor','31600000-0000-4000-8000-0000000000a1',true);
select set_config('s.mac_device','31600000-0000-4000-8000-0000000000a2',true);
create temporary table mac_begin on commit drop as select atum.matrix_local_executor_begin(
  current_setting('f.owner')::uuid,current_setting('s.mac_executor')::uuid,'enroll',
  current_setting('s.new_agent')::uuid,'SWEEP-MAC') r;
select atum.matrix_executor_finish(current_setting('f.owner')::uuid,current_setting('s.mac_executor')::uuid,
  (select (r->>'operationId')::uuid from mac_begin),'SweepMac',clock_timestamp()+interval '30 minutes');
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
    identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
    matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state,created_at)
select current_setting('s.mac_device')::uuid,current_setting('f.owner')::uuid,'Sweep Mac','26.6.2',
  decode(repeat('31',91),'hex'),atum_private.key_id(decode(repeat('31',91),'hex')),
  decode(repeat('32',91),'hex'),atum_private.key_id(decode(repeat('32',91),'hex')),
  '@owner:authority.test',r->>'deviceId','aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,
  array['terminal'],array['test-controller'],'active',clock_timestamp() from mac_begin;
select is(atum.matrix_executor_lease(current_setting('f.owner')::uuid,jsonb_build_object('operation','acquire',
  'executorId',current_setting('s.mac_executor'),'protocol',2))->>'held','true','native Mac holds the answering lease');
select set_config('s.mac_home',atum.matrix_agent_home_read(current_setting('f.owner')::uuid,
  current_setting('s.new_agent')::uuid)->>'homeId',true);
select atum_private.canonical_room_record(current_setting('f.owner')::uuid,null,
  current_setting('s.new_agent')::uuid,'!sweep-mac:authority.test');
update atum_private.agent_sweep_state set next_due_at=clock_timestamp()-interval '1 second'
  where agent=current_setting('s.new_agent')::uuid;

create function pg_temp.native_meta(p_sequence bigint) returns jsonb language sql as $$
  select jsonb_build_object('requestId',gen_random_uuid(),'commandId',gen_random_uuid(),'signer','mac_executor',
    'signerKeyId',(select key_id from atum_private.agent_home_mac_executor_keys
      where device_service_id=current_setting('s.mac_device')::uuid and status='active'),
    'deviceServiceId',current_setting('s.mac_device'),'sequence',p_sequence,
    'issuedAt',floor(extract(epoch from clock_timestamp()-interval '1 second')*1000)::bigint,
    'expiresAt',floor(extract(epoch from clock_timestamp()+interval '1 minute')*1000)::bigint,
    'nonce',lpad(p_sequence::text,43,'N'),'signature',repeat('S',86))
$$;
create function pg_temp.native_home() returns jsonb language sql as $$
  select jsonb_build_object('ownerUserId','@owner:authority.test','agentPrincipal',current_setting('s.new_agent'),
    'homeId',current_setting('s.mac_home'),'homeEpoch',p.home_epoch,'executorTerm',e.executor_term,
    'leaseId',e.lease_id,'leaseExpiresAtPlatform',floor(extract(epoch from e.lease_expires)*1000)::bigint)
  from atum_private.agent_home_placements p cross join lateral
    atum_private.agent_home_current_executor(current_setting('f.owner')::uuid,current_setting('s.new_agent')::uuid) e
  where p.home_id=current_setting('s.mac_home')::uuid
$$;
create function pg_temp.native_fence(p_occurrence uuid) returns jsonb language sql as $$
  select pg_temp.native_home()||jsonb_build_object('operation',jsonb_build_object('kind','job','id',p_occurrence))
$$;
create function pg_temp.native_call(p_envelope jsonb) returns jsonb language sql as $$
  select atum.matrix_agent_sweep_executor(current_setting('f.owner')::uuid,
    (select id from atum.assistants where principal=current_setting('s.new_agent')::uuid),p_envelope,
    p_envelope->'meta'->>'signerKeyId',true)
$$;
create function pg_temp.native_stage(p_occurrence uuid,p_outbox uuid,p_body text,p_payload text,p_sequence bigint)
returns jsonb language sql as $$
  with meta as (select pg_temp.native_meta(p_sequence) m)
  select atum.agent_home_publication_enqueue(current_setting('f.owner')::uuid,
    current_setting('s.new_agent')::uuid,jsonb_build_object(
      'fence',pg_temp.native_fence(p_occurrence),
      'expectedPlacementRevision',(select placement_revision from atum_private.agent_home_placements
        where home_id=current_setting('s.mac_home')::uuid),
      'moveSerializationRevision',(select placement_revision from atum_private.agent_home_placements
        where home_id=current_setting('s.mac_home')::uuid),
      'outboxId',p_outbox,'roomId','!sweep-mac:authority.test',
      'transactionId','native-sweep-'||p_outbox::text,'payloadSha256',p_body,
      'replay',jsonb_build_object('commandId',m->>'commandId','sequence',(m->>'sequence')::bigint,
        'issuedAt',(m->>'issuedAt')::bigint,'expiresAt',(m->>'expiresAt')::bigint,'nonce',m->>'nonce')),
    m->>'signerKeyId',true,'m.room.message',p_payload,0,1) from meta
$$;

create temporary table native_claim on commit drop as select pg_temp.native_call(jsonb_build_object(
  'meta',pg_temp.native_meta(1001),'home',pg_temp.native_home(),'request',jsonb_build_object(
    'profile','atum.agent-sweep/1','operation','claim','requestId',gen_random_uuid(),
    'leaseToken',(pg_temp.native_home()->>'leaseId')::uuid,'activity',pg_temp.activity('$native-owner:authority.test')))) r;
select is((select r->>'decision' from native_claim),'claimed','signed current Mac home claims through the native RPC');
create temporary table native_dispatch on commit drop as select pg_temp.native_call(jsonb_build_object(
  'meta',pg_temp.native_meta(1002),'fence',pg_temp.native_fence((select (r->>'occurrenceId')::uuid from native_claim)),
  'request',jsonb_build_object('profile','atum.agent-sweep/1','operation','dispatch',
    'occurrenceId',(select r->>'occurrenceId' from native_claim),'leaseToken',(pg_temp.native_home()->>'leaseId')::uuid,
    'activity',pg_temp.activity('$native-owner:authority.test')))) r;
select is((select (r#>>'{authorization,kind}')||':'||(r#>>'{authorization,attribution,lane}') from native_dispatch),
  'native:atum_managed','native dispatch returns one run-scoped attributed authorization');
select is((select count(*) from atum.cloud_admission_reservations where subject->>'occurrenceId'=
  (select r->>'occurrenceId' from native_claim)),0::bigint,'native Mac CPU creates no cloud compute reservation');
create temporary table native_settle on commit drop as select pg_temp.native_call(jsonb_build_object(
  'meta',pg_temp.native_meta(1003),'fence',pg_temp.native_fence((select (r->>'occurrenceId')::uuid from native_claim)),
  'request',jsonb_build_object('profile','atum.agent-sweep/1','operation','settle',
    'occurrenceId',(select r->>'occurrenceId' from native_claim),'leaseToken',(pg_temp.native_home()->>'leaseId')::uuid,
    'resultFingerprint',repeat('9',64),'usage',jsonb_build_object('computeSeconds',3,'modelAttempts',0,
      'inputTokens',0,'outputTokens',0,'modelMicroProtons',0),
    'scan',jsonb_build_object('digest',repeat('8',64),'watermarks',jsonb_build_object('googleMail',null,
      'googleCalendar',null,'atumChats',null,'conversation','native-event-1','memory',null),
      'sources',jsonb_build_array(jsonb_build_object('source','conversation','status','ok'))),
    'ownerEventWatermark',pg_temp.activity('$native-owner:authority.test')->'lastOwnerEvent',
    'commit',jsonb_build_object('kind','native','homeId',current_setting('s.mac_home'),
      'homeEpoch',(pg_temp.native_home()->>'homeEpoch')::bigint,
      'executorTerm',(pg_temp.native_home()->>'executorTerm')::bigint,
      'leaseId',pg_temp.native_home()->>'leaseId'),
    'outcome','answered','disposition','silent','findingHashes','[]'::jsonb,'outbox',null))) r;
select is((select (r->>'state')||':'||(r->>'disposition') from native_settle),'settled:silent',
  'native answered silence settles without an outbox');
select is((select delivery_disposition||':'||coalesce(delivery_queue_seq::text,'null')||':'||
  coalesce(delivery_home_generation::text,'null') from atum_private.cloud_occurrences
  where id=(select (r->>'occurrenceId')::uuid from native_claim)),'silent:null:null',
  'only native sweep silence relaxes legacy cloud queue/generation receipts');
select is((select models_used::text||':'||model_micro_protons_used from atum_private.agent_sweep_state
  where agent=current_setting('s.new_agent')::uuid),'1:100',
  'native managed settlement charges one authoritative full hold despite zero Mac-reported Protons');

-- Native offer staging is held before settlement, released only by completed/offer, and terminal
-- publication failures release the owner-scoped finding reservation.
update atum_private.agent_sweep_state set next_due_at=clock_timestamp()-interval '1 second'
  where agent=current_setting('s.new_agent')::uuid;
create temporary table native_offer_claim on commit drop as select pg_temp.native_call(jsonb_build_object(
  'meta',pg_temp.native_meta(1004),'home',pg_temp.native_home(),'request',jsonb_build_object(
    'profile','atum.agent-sweep/1','operation','claim','requestId',gen_random_uuid(),
    'leaseToken',(pg_temp.native_home()->>'leaseId')::uuid,'activity',pg_temp.activity('$native-owner:authority.test')))) r;
create temporary table native_offer_dispatch on commit drop as select pg_temp.native_call(jsonb_build_object(
  'meta',pg_temp.native_meta(1005),'fence',pg_temp.native_fence((select (r->>'occurrenceId')::uuid from native_offer_claim)),
  'request',jsonb_build_object('profile','atum.agent-sweep/1','operation','dispatch',
    'occurrenceId',(select r->>'occurrenceId' from native_offer_claim),'leaseToken',(pg_temp.native_home()->>'leaseId')::uuid,
    'activity',pg_temp.activity('$native-owner:authority.test')))) r;
select set_config('s.native_offer_outbox',gen_random_uuid()::text,true);
select set_config('s.native_offer_payload',encode(convert_to('{"msgtype":"m.text","body":"Native offer"}','utf8'),'base64'),true);
select set_config('s.native_offer_body',encode(extensions.digest(
  decode(current_setting('s.native_offer_payload'),'base64'),'sha256'),'hex'),true);
select set_config('s.native_finding',repeat('b',64),true);
select pg_temp.native_stage((select (r->>'occurrenceId')::uuid from native_offer_claim),
  current_setting('s.native_offer_outbox')::uuid,current_setting('s.native_offer_body'),
  current_setting('s.native_offer_payload'),1006);
select is((select state||':'||(next_attempt_at='infinity'::timestamptz)::text
  from atum_private.agent_home_publication_outbox where outbox_id=current_setting('s.native_offer_outbox')::uuid),
  'queued:true','native enqueue stages a normal wire receipt behind the settlement hold');
select is(jsonb_array_length((atum.agent_home_publication_claim_one(current_setting('s.native_offer_outbox')::uuid,
  'sweep-test',45))->'rows'),0,'inline publication claim is refused before native settlement');
select is(jsonb_array_length(atum.agent_sweep_pending_publications(8)),0,
  'a staged sweep held behind settlement is not listed for flag-off recovery');
create temporary table native_offer_settle on commit drop as select pg_temp.native_call(jsonb_build_object(
  'meta',pg_temp.native_meta(1007),'fence',pg_temp.native_fence((select (r->>'occurrenceId')::uuid from native_offer_claim)),
  'request',jsonb_build_object('profile','atum.agent-sweep/1','operation','settle',
    'occurrenceId',(select r->>'occurrenceId' from native_offer_claim),'leaseToken',(pg_temp.native_home()->>'leaseId')::uuid,
    'resultFingerprint',repeat('a',64),'usage',jsonb_build_object('computeSeconds',4,'modelAttempts',1,
      'inputTokens',900,'outputTokens',40,'modelMicroProtons',0),
    'scan',jsonb_build_object('digest',repeat('7',64),'watermarks',jsonb_build_object('googleMail','native-mail-1',
      'googleCalendar',null,'atumChats',null,'conversation','native-event-2','memory',null),
      'sources',jsonb_build_array(jsonb_build_object('source','google_mail','status','ok'),
        jsonb_build_object('source','conversation','status','ok'))),
    'ownerEventWatermark',pg_temp.activity('$native-owner:authority.test')->'lastOwnerEvent',
    'commit',jsonb_build_object('kind','native','homeId',current_setting('s.mac_home'),
      'homeEpoch',(pg_temp.native_home()->>'homeEpoch')::bigint,
      'executorTerm',(pg_temp.native_home()->>'executorTerm')::bigint,
      'leaseId',pg_temp.native_home()->>'leaseId'),
    'outcome','answered','disposition','offer','urgency','normal',
    'findingHashes',jsonb_build_array(current_setting('s.native_finding')),
    'outbox',jsonb_build_object('outboxId',current_setting('s.native_offer_outbox'),
      'bodySha256',current_setting('s.native_offer_body'))))) r;
select is((select (r->>'disposition')||':'||(r#>>'{publication,state}') from native_offer_settle),
  'offer:admitted','native completed offer settlement releases the staged publication');
select is(atum.agent_sweep_pending_publications(8),jsonb_build_array(current_setting('s.native_offer_outbox')::uuid),
  'settled native sweep offers are listed for flag-off recovery');
select is(jsonb_array_length((atum.agent_home_publication_claim_one(current_setting('s.native_offer_outbox')::uuid,
  'sweep-test',45))->'rows'),1,'inline publication claim succeeds only after offer settlement');
select is((select models_used::text||':'||model_micro_protons_used||':'||offers_used
  from atum_private.agent_sweep_state where agent=current_setting('s.new_agent')::uuid),'2:200:1',
  'native managed usage charges authoritative holds while normal offers use the nonurgent counter');
select ok((select expires_at between clock_timestamp()+interval '5 hours 59 minutes'
    and clock_timestamp()+interval '6 hours 1 minute' from atum_private.agent_sweep_findings
    where owner=current_setting('f.owner')::uuid and finding_hash=current_setting('s.native_finding')),
  'pending finding reservation has a bounded six-hour publication lease');
update atum_private.agent_home_publication_outbox set state='refused',refusal_reason='matrix_error',
  lease_token=null,lease_owner=null,lease_expires_at=null where outbox_id=current_setting('s.native_offer_outbox')::uuid;
select is((select count(*) from atum_private.agent_sweep_findings
  where finding_hash=current_setting('s.native_finding')),0::bigint,
  'refused publication releases its pending finding');
insert into atum_private.agent_sweep_findings(owner,finding_hash,agent,occurrence,state,expires_at)
  values(current_setting('f.owner')::uuid,repeat('c',64),current_setting('s.new_agent')::uuid,
    (select (r->>'occurrenceId')::uuid from native_offer_claim),'pending',clock_timestamp()+interval '6 hours');
update atum_private.agent_home_publication_outbox set state='uncertain',refusal_reason='effect_unknown'
  where outbox_id=current_setting('s.native_offer_outbox')::uuid;
select is((select state from atum_private.agent_sweep_findings where finding_hash=repeat('c',64)),
  'uncertain','uncertain publication keeps dedupe protection instead of releasing the finding');
select ok((select expires_at between clock_timestamp()+interval '29 days 23 hours'
    and clock_timestamp()+interval '30 days 1 hour' from atum_private.agent_sweep_findings
    where finding_hash=repeat('c',64)),
  'unknown-delivery dedupe protection is bounded');
insert into atum_private.agent_sweep_findings(owner,finding_hash,agent,occurrence,state,expires_at)
  values(current_setting('f.owner')::uuid,repeat('d',64),current_setting('s.new_agent')::uuid,
    (select (r->>'occurrenceId')::uuid from native_offer_claim),'pending',clock_timestamp()-interval '1 second');
select atum.agent_home_publication_claim_one(current_setting('s.native_offer_outbox')::uuid,'sweep-test',45);
select ok((select state='uncertain' from atum_private.agent_sweep_findings where finding_hash=repeat('d',64))
    and (select sweep_terminal_disposition='offer' from atum_private.cloud_occurrences
      where id=(select (r->>'occurrenceId')::uuid from native_offer_claim)),
  'expiry with unknown delivery holds the finding and does not pretend the offer was silent');
update atum_private.agent_home_publication_outbox set state='refused',refusal_reason='matrix_error'
  where outbox_id=current_setting('s.native_offer_outbox')::uuid;
select ok(not exists(select 1 from atum_private.agent_sweep_findings
    where finding_hash in (repeat('c',64),repeat('d',64))),
  'a read-back that proves absence releases the held unknown-delivery findings');
insert into atum_private.agent_sweep_findings(owner,finding_hash,agent,occurrence,state,expires_at)
  values(current_setting('f.owner')::uuid,repeat('9',64),current_setting('s.new_agent')::uuid,
    (select (r->>'occurrenceId')::uuid from native_offer_claim),'pending',clock_timestamp()-interval '1 second');
select atum.agent_home_publication_claim_one(current_setting('s.native_offer_outbox')::uuid,'sweep-test',45);
select ok(not exists(select 1 from atum_private.agent_sweep_findings where finding_hash=repeat('9',64))
    and (select sweep_terminal_disposition='silent' from atum_private.cloud_occurrences
      where id=(select (r->>'occurrenceId')::uuid from native_offer_claim)),
  'publisher recovery releases a definitively unpublished expired offer');
insert into atum_private.agent_sweep_findings(owner,finding_hash,agent,occurrence,state,expires_at)
  values(current_setting('f.owner')::uuid,repeat('8',64),current_setting('s.new_agent')::uuid,
    (select (r->>'occurrenceId')::uuid from native_offer_claim),'uncertain',clock_timestamp()-interval '1 second');
select atum.agent_home_publication_claim_one(current_setting('s.native_offer_outbox')::uuid,'sweep-test',45);
select is((select count(*) from atum_private.agent_sweep_findings where finding_hash=repeat('8',64)),0::bigint,
  'expired unknown-delivery protection is released at its bound');
select is(pg_temp.err(format($sql$select atum.matrix_agent_sweep_executor(%L,%L,%L::jsonb,%L,false)$sql$,
  current_setting('f.owner'),(select id from atum.assistants where principal=current_setting('s.new_agent')::uuid),
  jsonb_build_object('meta',pg_temp.native_meta(1010),'home',pg_temp.native_home(),'request',jsonb_build_object(
    'profile','atum.agent-sweep/1','operation','claim','requestId',gen_random_uuid(),
    'leaseToken',pg_temp.native_home()->>'leaseId','activity',pg_temp.activity()))::text,
  (select key_id from atum_private.agent_home_mac_executor_keys where device_service_id=current_setting('s.mac_device')::uuid and status='active'))),
  'P0001:matrix_invalid:invalid','an owner bearer cannot forge native runtime authority');

select * from finish();
rollback;
