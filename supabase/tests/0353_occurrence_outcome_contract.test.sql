begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(27);
\ir ../../scripts/cloud-file-test-fixture.sql

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text; v_detail text;
begin execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text,v_detail=pg_exception_detail;
  return v_state||':'||v_msg||coalesce(':'||nullif(v_detail,''),'');
end $$;
create function pg_temp.activity() returns jsonb language sql as $$
  select jsonb_build_object('lastOwnerEvent',jsonb_build_object('eventId','$outcome-owner:test',
      'at',floor(extract(epoch from transaction_timestamp()-interval '12 minutes')*1000)::bigint),
    'lastDialogueAt',floor(extract(epoch from transaction_timestamp()-interval '11 minutes')*1000)::bigint,
    'busy',false,'pendingWork',false,'pendingApproval',false,'typing',false)
$$;
create function pg_temp.receipt(p_stage text,p_code text,p_retryable boolean,p_disposition text,
  p_native boolean default false) returns jsonb language sql as $$
  select jsonb_build_object('profile','atum.occurrence-outcome/1','stage',p_stage,'code',p_code,
    'retryable',p_retryable,'disposition',p_disposition,'native',case when p_native then
      jsonb_build_object('jobId','sys_followup_sweep_v1','executionId','exec_0353') else 'null'::jsonb end)
$$;
create function pg_temp.agent(p_input jsonb) returns jsonb language sql as $$
  select atum.cloud_controller_agent('16100000-0000-4000-8000-000000000001',repeat('c',64),
    current_setting('f.executor')::uuid,jsonb_build_object('executorId',current_setting('f.executor'))||p_input)
$$;
create function pg_temp.occ(p_op text,p_extra jsonb default '{}') returns jsonb language sql as $$
  select atum.cloud_controller_occurrence('16100000-0000-4000-8000-000000000001',repeat('c',64),
    current_setting('f.executor')::uuid,jsonb_build_object('operation',p_op,'executorId',current_setting('f.executor'),
      'protocol',3)||case when p_op in ('claim','dispatch') then
        jsonb_build_object('leaseToken',current_setting('t.term')) else '{}'::jsonb end||p_extra)
$$;
create function pg_temp.occ_turn(p_schedule text) returns jsonb language plpgsql as $$
declare c jsonb; q jsonb; t jsonb;
begin
  c:=pg_temp.occ('claim',jsonb_build_object('scheduleId',p_schedule,
    'occurrenceAt',floor(extract(epoch from clock_timestamp())*1000)::bigint-1000,
    'definitionDigest',repeat('9',64),'catchupWindowMs',1800000,'roomId','!outcome:test'));
  q:=pg_temp.agent(jsonb_build_object('operation','enqueue','source','occurrence','occurrenceId',c->>'occurrenceId',
    'origin','{"kind":"schedule"}'::jsonb));
  t:=pg_temp.agent(jsonb_build_object('operation','take','leaseToken',current_setting('t.term')));
  if t->'item'->>'seq' is distinct from q->>'seq' then raise exception 'wrong queue item'; end if;
  perform pg_temp.occ('dispatch',jsonb_build_object('occurrenceId',c->>'occurrenceId'));
  perform pg_temp.agent(jsonb_build_object('operation','dispatched','seq',(q->>'seq')::bigint,
    'leaseToken',current_setting('t.term'),'invocationId',c->>'occurrenceId'));
  return jsonb_build_object('seq',(q->>'seq')::bigint,'id',c->>'occurrenceId');
end $$;
create function pg_temp.outbox(p_id uuid) returns jsonb language sql as $$
  select jsonb_build_object('outboxId',p_id,'kind','answer','bodySha256',repeat('0b',32),
    'bodyKey','v1/'||current_setting('f.owner')||'/'||current_setting('f.agent')||'/outbox/'||p_id)
$$;
create function pg_temp.binding() returns jsonb language sql as $$
  select jsonb_build_object('connectionRef','future:owner','scopeRef','future:scope',
    'descriptorRevision',7,'authorityRevision',19)
$$;
create function pg_temp.admission() returns jsonb language sql as $$
  select jsonb_build_object('profile','atum.agent-sources/1','snapshotRevision',31,
    'snapshotDigest',repeat('a',64),'sources',jsonb_build_array(jsonb_build_object(
      'descriptor',jsonb_build_object('id','plugin:future:source','kind','future.kind',
        'connectionRef','future:owner','optOutGate',null,'revision',7,'scopeRef','future:scope',
        'readCapabilities',jsonb_build_array(jsonb_build_object('operationRef','future.read','backgroundSafe',true)),
        'scan',jsonb_build_object('operationRef','future.read','cursorSemantics','opaque-v1'),
        'provenanceTags',jsonb_build_array('future-derived'),'policyTags',jsonb_build_array('owner-only')),
      'binding',pg_temp.binding())))
$$;
create function pg_temp.scan_failed() returns jsonb language sql as $$
  select jsonb_build_object('digest',repeat('f',64),'sourceSnapshotDigest',repeat('a',64),
    'cursorDeltas','{}'::jsonb,'sources',jsonb_build_array(jsonb_build_object(
      'sourceId','plugin:future:source','binding',pg_temp.binding(),'status','failed','evidenceIds','[]'::jsonb,
      'provenanceTags',jsonb_build_array('future-derived'),'policyTags',jsonb_build_array('owner-only'))))
$$;
create function pg_temp.v21(p_input jsonb) returns jsonb language sql as $$
  select atum.cloud_controller_agent_sweep_v2(
    '16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
    p_input,pg_temp.admission(),(atum.agent_source_gates_read(current_setting('f.owner')::uuid,
      current_setting('f.agent')::uuid)->>'revision')::bigint)
$$;

select has_column('atum_private','cloud_occurrences','outcome_stage','0353 adds typed stage');
select has_column('atum_private','cloud_occurrences','outcome_code','0353 adds the closed outcome code');
select has_column('atum_private','cloud_occurrences','outcome_retryable','0353 adds retryability');
select has_column('atum_private','cloud_occurrences','outcome_disposition','0353 adds typed disposition');
select has_column('atum_private','cloud_occurrences','native_job_id','0353 adds native job identity');
select has_column('atum_private','cloud_occurrences','native_execution_id','0353 adds native execution identity');
select has_column('atum_private','cloud_occurrences','sweep_failure_code','0353 closes H8 with an operator sweep code');
select ok(atum_private.occurrence_outcome_valid(pg_temp.receipt('script','script_failed',true,'failed',true)),
  'the shared native script failure receipt is valid');
select ok(not atum_private.occurrence_outcome_valid(
  pg_temp.receipt('script','script_failed',true,'failed',true)||'{"exception":"secret"}'::jsonb),
  'arbitrary exception content is rejected');
select ok(not atum_private.occurrence_outcome_valid(
  jsonb_set(pg_temp.receipt('preflight','preflight_failed',true,'failed'),'{code}','"raw_exception"')),
  'unknown codes are rejected');
select ok(not atum_private.occurrence_outcome_valid(
  jsonb_set(pg_temp.receipt('delivery','completed',false,'delivered'),'{native}','{"jobId":"only-one"}'::jsonb)),
  'native job and execution identifiers are all-or-none');
select ok(has_function_privilege('service_role','atum.cloud_controller_agent(uuid,text,uuid,jsonb)','EXECUTE')
  and has_function_privilege('service_role','atum.cloud_controller_agent_sweep_v2(uuid,text,uuid,jsonb,jsonb,bigint)','EXECUTE')
  and not has_function_privilege('authenticated','atum_private.cloud_occurrence_outcome_store(uuid,jsonb)','EXECUTE'),
  'public controller seams remain service-only and the storage helper remains private');

select set_config('t.term',(select token::text from atum_private.matrix_executor_leases
    where agent=current_setting('f.agent')::uuid),true),
  set_config('t.gen',(select generation::text from atum_private.cloud_lease_generations
    where agent=current_setting('f.agent')::uuid),true);
select atum.cloud_controller_invocation('16100000-0000-4000-8000-000000000001',jsonb_build_object(
  'operation','complete','executorId',current_setting('f.executor'),'protocol',3,'admission','automatic',
  'leaseToken',current_setting('t.term'),'roomId','!files:test','eventId','$files','requestHash',repeat('a',64),
  'senderDevice','OWNER','invocationId',current_setting('f.invocation'),'outcome','answered',
  'usage',jsonb_build_object('computeSeconds',1)));
update ledger.cloud_trial_grants set compute_total=10000 where owner=current_setting('f.owner')::uuid;

create temporary table scheduled as select pg_temp.occ_turn('outcome-contract') r;
grant select on scheduled to service_role;
set local role service_role;
select pg_temp.agent(jsonb_build_object('operation','commit','seq',(select (r->>'seq')::bigint from scheduled),
  'leaseToken',current_setting('t.term'),'leaseGeneration',current_setting('t.gen')::bigint,
  'occurrenceId',(select r->>'id' from scheduled),'outcome','failed','usage',jsonb_build_object('computeSeconds',2),
  'expectedGeneration',0,'outbox',pg_temp.outbox('35300000-0000-4000-8000-000000000001'),
  'occurrenceOutcome',pg_temp.receipt('preflight','tools_policy_mismatch',false,'failed')));
select pg_temp.agent(jsonb_build_object('operation','published',
  'outboxId','35300000-0000-4000-8000-000000000001','publishedEvent','$outcome-scheduled:test'));
reset role;
select is((select outcome_stage||':'||outcome_code||':'||outcome_retryable::text||':'||outcome_disposition
    from atum_private.cloud_occurrences where id=(select (r->>'id')::uuid from scheduled)),
  'preflight:tools_policy_mismatch:false:failed','a scheduled pre-inference failure remains a typed failure');
select is((select native_job_id is null and native_execution_id is null from atum_private.cloud_occurrences
    where id=(select (r->>'id')::uuid from scheduled)),true,'cloud scheduled runs keep native identity null');
select ok((select atum_private.cloud_occurrence_json(o)->'occurrenceOutcome'=
    pg_temp.receipt('preflight','tools_policy_mismatch',false,'failed') from atum_private.cloud_occurrences o
    where id=(select (r->>'id')::uuid from scheduled)),'the existing occurrence receipt projection carries the typed outcome');

create temporary table legacy_scheduled as select pg_temp.occ_turn('outcome-legacy') r;
grant select on legacy_scheduled to service_role;
set local role service_role;
select pg_temp.agent(jsonb_build_object('operation','commit','seq',(select (r->>'seq')::bigint from legacy_scheduled),
  'leaseToken',current_setting('t.term'),'leaseGeneration',current_setting('t.gen')::bigint,
  'occurrenceId',(select r->>'id' from legacy_scheduled),'outcome','answered','usage',jsonb_build_object('computeSeconds',1),
  'expectedGeneration',0,'outbox',pg_temp.outbox('35300000-0000-4000-8000-000000000002')));
select pg_temp.agent(jsonb_build_object('operation','published',
  'outboxId','35300000-0000-4000-8000-000000000002','publishedEvent','$outcome-legacy:test'));
reset role;
select ok((select outcome_stage is null and not (atum_private.cloud_occurrence_json(o) ? 'occurrenceOutcome')
    from atum_private.cloud_occurrences o where id=(select (r->>'id')::uuid from legacy_scheduled)),
  'legacy scheduled commits and projections remain byte-compatible');

create temporary table direct_complete as select pg_temp.occ_turn('outcome-direct-complete') r;
grant select on direct_complete to service_role;
set local role service_role;
select atum.cloud_controller_occurrence('16100000-0000-4000-8000-000000000001',repeat('c',64),
  current_setting('f.executor')::uuid,jsonb_build_object('operation','complete',
    'executorId',current_setting('f.executor'),'protocol',4,
    'occurrenceId',(select r->>'id' from direct_complete),'outcome','uncertain',
    'usage',jsonb_build_object('computeSeconds',0),
    'occurrenceOutcome',pg_temp.receipt('model','submission_unknown',false,'uncertain'))) as direct_result \gset
reset role;
select is((:'direct_result'::jsonb)#>>'{occurrenceOutcome,code}','submission_unknown',
  'protocol-4 direct completion returns the typed receipt');
select is((select state||':'||outcome||':'||outcome_code||':'||outcome_disposition
    from atum_private.cloud_occurrences where id=(select (r->>'id')::uuid from direct_complete)),
  'completed:uncertain:submission_unknown:uncertain','protocol-4 direct completion persists atomically');
update atum_private.cloud_agent_queue set state='dropped',terminal_reason='test'
  where occurrence_id=(select (r->>'id')::uuid from direct_complete);

select atum_private.canonical_room_record(current_setting('f.owner')::uuid,null,
  current_setting('f.agent')::uuid,'!outcome-sweep:authority.test');
select set_config('s.assistant',(select id::text from atum.assistants
  where owner_principal=current_setting('f.owner')::uuid and principal=current_setting('f.agent')::uuid),true);
select set_config('s.owner_zone',(select name from pg_timezone_names
  where extract(hour from clock_timestamp() at time zone name)::integer between 10 and 18
  order by (name like 'Etc/%') desc,name limit 1),true);
select atum.owner_time_zone_report(current_setting('f.owner')::uuid,current_setting('s.owner_zone'));
update atum_private.agent_sweep_policy set mode='all',managed_call_ceiling_micro_protons=100,
  google_call_ceiling_micro_protons=200;
select atum_private.agent_sweep_ensure_v11(current_setting('f.owner')::uuid,current_setting('s.assistant')::uuid);
select atum_private.agent_home_ensure(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid);
update atum_private.agent_sweep_state set next_due_at=clock_timestamp()-interval '1 second',
  source_cursors='{}'::jsonb,source_cursor_bindings='{}'::jsonb
  where agent=current_setting('f.agent')::uuid;

create temporary table sweep_claim as select pg_temp.v21(jsonb_build_object(
  'profile','atum.agent-sweep/2.1','operation','claim','requestId',gen_random_uuid(),
  'leaseToken',current_setting('t.term'),'activity',pg_temp.activity())) r;
select is((select r->>'profile' from sweep_claim),'atum.agent-sweep/2.1','the new sweep minor is negotiated explicitly');
create temporary table sweep_take as select pg_temp.agent(jsonb_build_object(
  'operation','take','leaseToken',current_setting('t.term'))) r;
create temporary table sweep_dispatch as select pg_temp.v21(jsonb_build_object(
  'profile','atum.agent-sweep/2.1','operation','dispatch','occurrenceId',(select r->>'occurrenceId' from sweep_claim),
  'leaseToken',current_setting('t.term'),'activity',pg_temp.activity())) r;
select is((select r->>'profile'||':'||(r->>'decision')||':'||coalesce(r->>'reason','none') from sweep_dispatch),
  'atum.agent-sweep/2.1:dispatched:none',
  '2.1 preserves the existing dispatch path');
create temporary table sweep_settle as select pg_temp.v21(jsonb_build_object(
  'profile','atum.agent-sweep/2.1','operation','settle','occurrenceId',(select r->>'occurrenceId' from sweep_claim),
  'leaseToken',current_setting('t.term'),'resultFingerprint',repeat('d',64),
  'usage',jsonb_build_object('computeSeconds',1,'modelAttempts',0,'inputTokens',0,'outputTokens',0,'modelMicroProtons',0),
  'scan',pg_temp.scan_failed(),'ownerEventWatermark',pg_temp.activity()->'lastOwnerEvent',
  'commit',jsonb_build_object('kind','cloud','queueSeq',(select (r#>>'{item,seq}')::bigint from sweep_take),
    'expectedHomeGeneration',coalesce((select generation from atum_private.cloud_agent_home
      where agent_principal=current_setting('f.agent')::uuid),0)),
  'outcome','failed','disposition','none','findingHashes','[]'::jsonb,'outbox',null,
  'occurrenceOutcome',pg_temp.receipt('script','source_failed',true,'failed',true))) r;
select is((select r->>'profile'||':'||(r->>'state') from sweep_settle),'atum.agent-sweep/2.1:settled',
  '2.1 settles through the existing exactly-once ledger');
select is((select r#>>'{occurrenceOutcome,code}' from sweep_settle),'source_failed',
  'the settlement returns the persisted cause');
select is((select outcome||':'||outcome_stage||':'||outcome_code||':'||outcome_disposition||':'||sweep_failure_code
    from atum_private.cloud_occurrences where id=(select (r->>'occurrenceId')::uuid from sweep_claim)),
  'failed:script:source_failed:failed:source_failed','a source failure with zero model attempts remains failed and visible');
select is((select native_job_id||':'||native_execution_id from atum_private.cloud_occurrences
    where id=(select (r->>'occurrenceId')::uuid from sweep_claim)),
  'sys_followup_sweep_v1:exec_0353','native execution identity is persisted as a pair');
select is((select sweep_result_fingerprint from atum_private.cloud_occurrences
    where id=(select (r->>'occurrenceId')::uuid from sweep_claim)),repeat('d',64),
  'outcome metadata does not alter the result fingerprint');
select is(pg_temp.v21(jsonb_build_object(
  'profile','atum.agent-sweep/2.1','operation','settle','occurrenceId',(select r->>'occurrenceId' from sweep_claim),
  'leaseToken',current_setting('t.term'),'resultFingerprint',repeat('d',64),
  'usage',jsonb_build_object('computeSeconds',1,'modelAttempts',0,'inputTokens',0,'outputTokens',0,'modelMicroProtons',0),
  'scan',pg_temp.scan_failed(),'ownerEventWatermark',pg_temp.activity()->'lastOwnerEvent',
  'commit',jsonb_build_object('kind','cloud','queueSeq',(select (r#>>'{item,seq}')::bigint from sweep_take),
    'expectedHomeGeneration',coalesce((select generation from atum_private.cloud_agent_home
      where agent_principal=current_setting('f.agent')::uuid),0)),
  'outcome','failed','disposition','none','findingHashes','[]'::jsonb,'outbox',null,
  'occurrenceOutcome',pg_temp.receipt('script','source_failed',true,'failed',true)))::text,
  (select r::text from sweep_settle),'an identical typed settlement replays exactly');
select ok(pg_temp.err(format($sql$select pg_temp.v21(%L::jsonb)$sql$,jsonb_build_object(
  'profile','atum.agent-sweep/2.1','operation','settle','occurrenceId',(select r->>'occurrenceId' from sweep_claim),
  'leaseToken',current_setting('t.term'),'resultFingerprint',repeat('d',64),
  'usage',jsonb_build_object('computeSeconds',1,'modelAttempts',0,'inputTokens',0,'outputTokens',0,'modelMicroProtons',0),
  'scan',pg_temp.scan_failed(),'ownerEventWatermark',pg_temp.activity()->'lastOwnerEvent',
  'commit',jsonb_build_object('kind','cloud','queueSeq',(select (r#>>'{item,seq}')::bigint from sweep_take),
    'expectedHomeGeneration',0),'outcome','failed','disposition','none','findingHashes','[]'::jsonb,'outbox',null,
  'occurrenceOutcome',pg_temp.receipt('script','script_failed',true,'failed',true))::text))
  like 'PT409:matrix_conflict:%','changing a durable outcome receipt conflicts');

select * from finish();
rollback;
