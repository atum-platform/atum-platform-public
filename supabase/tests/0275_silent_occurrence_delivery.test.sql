begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(44);
\ir ../../scripts/cloud-file-test-fixture.sql

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text; v_detail text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text,v_detail=pg_exception_detail;
  return v_state||':'||v_msg||coalesce(':'||nullif(v_detail,''),'');
end $$;
create function pg_temp.term() returns uuid language sql as $$
  select current_setting('t.term')::uuid $$;
create function pg_temp.gen() returns bigint language sql as $$
  select current_setting('t.gen')::bigint $$;
create function pg_temp.agent(p_input jsonb) returns jsonb language sql as $$
  select atum.cloud_controller_agent('16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
    jsonb_build_object('executorId',current_setting('f.executor'))||p_input) $$;
create function pg_temp.agent_err(p_input jsonb) returns text language sql as $$
  select pg_temp.err(format('select pg_temp.agent(%L)',p_input)) $$;
create function pg_temp.take() returns jsonb language sql as $$
  select pg_temp.agent(jsonb_build_object('operation','take','leaseToken',pg_temp.term())) $$;
create function pg_temp.outbox(p_id uuid) returns jsonb language sql as $$
  select jsonb_build_object('outboxId',p_id,'kind','answer','bodySha256',repeat('0b',32),
    'bodyKey','v1/'||current_setting('f.owner')||'/'||current_setting('f.agent')||'/outbox/'||p_id) $$;
create function pg_temp.home(p_generation bigint) returns jsonb language sql as $$
  select jsonb_build_object('generation',p_generation,
    'manifestKey','v1/'||current_setting('f.owner')||'/'||current_setting('f.agent')||'/generations/'||p_generation||'.manifest',
    'manifestSha256',repeat('3',64),'sizeBytes',1024,'imageDigest','sha256:'||repeat('a1',32),
    'configDigest','sha256:'||repeat('c1',32),'quiesced',true) $$;
create function pg_temp.occ(p_op text,p_extra jsonb default '{}') returns jsonb language sql as $$
  select atum.cloud_controller_occurrence('16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
    jsonb_build_object('operation',p_op,'executorId',current_setting('f.executor'),'protocol',3)||
    case when p_op in ('claim','dispatch') then jsonb_build_object('leaseToken',pg_temp.term()::text) else '{}'::jsonb end||p_extra) $$;
create function pg_temp.occ_turn(p_schedule text,p_dispatch boolean default true) returns jsonb language plpgsql as $$
declare c jsonb; s jsonb; t jsonb; d jsonb;
begin
  c:=pg_temp.occ('claim',jsonb_build_object('scheduleId',p_schedule,
    'occurrenceAt',floor(extract(epoch from clock_timestamp())*1000)::bigint-1000,
    'definitionDigest',repeat('9',64),'catchupWindowMs',1800000,'roomId','!cron:test'));
  s:=pg_temp.agent(jsonb_build_object('operation','enqueue','source','occurrence','occurrenceId',c->>'occurrenceId',
    'origin','{"kind":"schedule"}'::jsonb));
  t:=pg_temp.take();
  if t->'item'->>'seq' is distinct from s->>'seq' then raise exception 'occ_turn(%): wrong queue item',p_schedule; end if;
  if p_dispatch then
    d:=pg_temp.occ('dispatch',jsonb_build_object('occurrenceId',c->>'occurrenceId'));
    perform pg_temp.agent(jsonb_build_object('operation','dispatched','seq',(s->>'seq')::bigint,
      'leaseToken',pg_temp.term(),'invocationId',c->>'occurrenceId'));
  end if;
  return jsonb_build_object('seq',(s->>'seq')::bigint,'id',c->>'occurrenceId','reservation',d->'budget'->>'reservationId');
end $$;
create function pg_temp.silent(p_seq bigint,p_id text,p_expected bigint,p_home jsonb default null,p_extra jsonb default '{}')
returns jsonb language sql as $$
  select pg_temp.agent(jsonb_build_object('operation','commit','seq',p_seq,'leaseToken',pg_temp.term(),
    'leaseGeneration',pg_temp.gen(),'occurrenceId',p_id,'outcome','answered','delivery','silent',
    'usage',jsonb_build_object('computeSeconds',7),'expectedGeneration',p_expected)
    ||case when p_home is null then '{}'::jsonb else jsonb_build_object('home',p_home) end||p_extra) $$;
create function pg_temp.activity(p_destination text) returns text language sql as $$
  select i.activity from atum_private.matrix_execution_inventory(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid) i
  where i.destination=p_destination $$;
create function pg_temp.silent_err(p_seq bigint,p_id text,p_expected bigint) returns text language sql as $$
  select pg_temp.err(format('select pg_temp.silent(%s,%L,%s)',p_seq,p_id,p_expected)) $$;
create function pg_temp.delivered_occurrence(p_seq bigint,p_id text,p_expected bigint,p_outbox uuid) returns jsonb language sql as $$
  select pg_temp.agent(jsonb_build_object('operation','commit','seq',p_seq,'leaseToken',pg_temp.term(),
    'leaseGeneration',pg_temp.gen(),'occurrenceId',p_id,'outcome','answered','usage',jsonb_build_object('computeSeconds',3),
    'expectedGeneration',p_expected,'outbox',pg_temp.outbox(p_outbox))) $$;
create function pg_temp.inv(p_op text,p_event text,p_extra jsonb default '{}') returns jsonb language sql as $$
  select atum.cloud_controller_invocation('16100000-0000-4000-8000-000000000001',jsonb_build_object(
    'operation',p_op,'executorId',current_setting('f.executor'),'roomId','!silent:test','eventId',p_event,
    'requestHash',repeat('5',64),'senderDevice','PHONE4TQ2N','protocol',3,'admission','automatic','leaseToken',pg_temp.term()::text)||p_extra) $$;
create function pg_temp.matrix_turn(p_event text) returns jsonb language plpgsql as $$
declare s jsonb; t jsonb; c jsonb;
begin
  s:=pg_temp.agent(jsonb_build_object('operation','enqueue','source','matrix','roomId','!silent:test','eventId',p_event,
    'requestHash',repeat('5',64),'hashVersion',2,'senderDevice','PHONE4TQ2N','origin','{"kind":"other"}'::jsonb));
  t:=pg_temp.take();
  if t->'item'->>'seq' is distinct from s->>'seq' then raise exception 'matrix_turn(%): wrong queue item',p_event; end if;
  c:=pg_temp.inv('claim',p_event);
  perform pg_temp.inv('dispatch',p_event,jsonb_build_object('invocationId',c->>'invocationId'));
  perform pg_temp.agent(jsonb_build_object('operation','dispatched','seq',(s->>'seq')::bigint,
    'leaseToken',pg_temp.term(),'invocationId',c->>'invocationId'));
  return jsonb_build_object('seq',(s->>'seq')::bigint,'id',c->>'invocationId');
end $$;
create function pg_temp.delivered_turn(p_seq bigint,p_id text,p_expected bigint,p_outbox uuid) returns jsonb language sql as $$
  select pg_temp.agent(jsonb_build_object('operation','commit','seq',p_seq,'leaseToken',pg_temp.term(),
    'leaseGeneration',pg_temp.gen(),'invocationId',p_id,'outcome','answered','usage',jsonb_build_object('computeSeconds',3),
    'expectedGeneration',p_expected,'outbox',pg_temp.outbox(p_outbox))) $$;

select is((select count(*) from information_schema.columns where table_schema='atum_private' and table_name='cloud_occurrences'
    and column_name in ('delivery_disposition','delivery_queue_seq','delivery_home_generation')),3::bigint,
  'the occurrence stores the delivery disposition and its replay coordinates');
select is((select count(*) from pg_constraint where conrelid='atum_private.cloud_occurrences'::regclass
    and conname in ('cloud_occurrences_delivery_disposition_check','cloud_occurrences_delivery_queue_seq_check',
      'cloud_occurrences_delivery_home_generation_check','cloud_occurrences_delivery_record_check')),4::bigint,
  'all four delivery constraints are installed');
select ok(has_function_privilege('service_role','atum.cloud_controller_agent(uuid,text,uuid,jsonb)','EXECUTE')
    and has_function_privilege('service_role','atum.matrix_agent_routine_runs(uuid,uuid,uuid)','EXECUTE')
    and not has_function_privilege('authenticated','atum.cloud_controller_agent(uuid,text,uuid,jsonb)','EXECUTE')
    and not has_function_privilege('authenticated','atum.matrix_agent_routine_runs(uuid,uuid,uuid)','EXECUTE'),
  'the controller and owner projections retain their service-only boundary');

select set_config('t.term',(select token::text from atum_private.matrix_executor_leases
    where agent=current_setting('f.agent')::uuid),true),
  set_config('t.gen',(select generation::text from atum_private.cloud_lease_generations
    where agent=current_setting('f.agent')::uuid),true);
-- The shared fixture leaves one admitted turn open. Close it before admitting occurrences.
select atum.cloud_controller_invocation('16100000-0000-4000-8000-000000000001',jsonb_build_object(
  'operation','complete','executorId',current_setting('f.executor'),'protocol',3,'admission','automatic',
  'leaseToken',pg_temp.term()::text,'roomId','!files:test','eventId','$files','requestHash',repeat('a',64),
  'senderDevice','OWNER','invocationId',current_setting('f.invocation'),'outcome','answered',
  'usage',jsonb_build_object('computeSeconds',3)));

-- Strict shape refusals leave the dispatched occurrence untouched. Its ordinary delivered commit
-- then proves old controllers remain valid and records the opposite replay disposition.
create temporary table delivered_case on commit drop as select pg_temp.occ_turn('silent-shapes') r;
grant select on delivered_case to service_role;
set local role service_role;
select pg_temp.agent_err(jsonb_build_object('operation','commit','seq',(select r->'seq' from delivered_case),
  'leaseToken',pg_temp.term(),'leaseGeneration',pg_temp.gen(),'occurrenceId',(select r->>'id' from delivered_case),
  'outcome','answered','delivery','silent','usage','{"computeSeconds":3}'::jsonb,'expectedGeneration',0,
  'outbox',pg_temp.outbox('27500000-0000-4000-8000-000000000001'))) as with_outbox \gset
select pg_temp.agent_err(jsonb_build_object('operation','commit','seq',(select r->'seq' from delivered_case),
  'leaseToken',pg_temp.term(),'leaseGeneration',pg_temp.gen(),'occurrenceId',(select r->>'id' from delivered_case),
  'outcome','stopped','delivery','silent','usage','{"computeSeconds":3}'::jsonb,'expectedGeneration',0)) as stopped \gset
select pg_temp.agent_err(jsonb_build_object('operation','commit','seq',(select r->'seq' from delivered_case),
  'leaseToken',pg_temp.term(),'leaseGeneration',pg_temp.gen(),'occurrenceId',(select r->>'id' from delivered_case),
  'outcome','answered','usage','{"computeSeconds":3}'::jsonb,'expectedGeneration',0)) as no_delivery \gset
reset role;
select is(:'with_outbox'::text,'P0001:matrix_invalid:invalid','silent commit forbids an outbox');
select is(:'stopped'::text,'P0001:matrix_invalid:invalid','silent commit is answered, never stopped');
select is(:'no_delivery'::text,'P0001:matrix_invalid:invalid','an occurrence cannot omit both delivery and outbox');
select is((select state from atum_private.cloud_occurrences where id=(select (r->>'id')::uuid from delivered_case)),
  'dispatched','strict-shape refusals leave the occurrence dispatched');
set local role service_role;
select pg_temp.delivered_occurrence((select (r->>'seq')::bigint from delivered_case),(select r->>'id' from delivered_case),0,
  '27500000-0000-4000-8000-000000000002') as delivered_result \gset
select pg_temp.agent_err(jsonb_build_object('operation','commit','seq',(select r->'seq' from delivered_case),
  'leaseToken',pg_temp.term(),'leaseGeneration',pg_temp.gen(),'occurrenceId',(select r->>'id' from delivered_case),
  'outcome','answered','delivery','silent','usage','{"computeSeconds":3}'::jsonb,'expectedGeneration',0)) as delivered_to_silent \gset
reset role;
select ok((:'delivered_result'::jsonb)->>'transactionId' is not null
    and (:'delivered_result'::jsonb)->'homeGeneration'='0'::jsonb,
  'the legacy delivered occurrence commit remains valid without negotiating 1.8');
select is((select state||':'||outcome||':'||delivery_disposition||':'||delivery_home_generation
    from atum_private.cloud_occurrences where id=(select (r->>'id')::uuid from delivered_case)),
  'completed:answered:delivered:0','a delivered occurrence records the delivered disposition');
select is((select count(*) from atum_private.cloud_agent_outbox where queue_seq=(select (r->>'seq')::bigint from delivered_case)),
  1::bigint,'the legacy delivered commit still creates its recoverable outbox row');
select is(:'delivered_to_silent'::text,'PT409:matrix_conflict:wrong_state',
  'a delivered completion cannot replay as silent');

-- Silent delivery completes, advances home, settles answered billing and leaves no outbox in one transaction.
create temporary table silent_case on commit drop as select pg_temp.occ_turn('silent-main') r;
grant select on silent_case to service_role;
select atum.cloud_admission_model_reserve((select (r->>'reservation')::uuid from silent_case),'silent-call','default',300);
select atum.cloud_admission_charge((select (r->>'reservation')::uuid from silent_case),'silent-call',90);
set local role service_role;
select pg_temp.silent((select (r->>'seq')::bigint from silent_case),(select r->>'id' from silent_case),0,pg_temp.home(1)) as silent_result \gset
reset role;
select ok((:'silent_result'::jsonb)->>'transactionId' is not null
    and (:'silent_result'::jsonb)->'homeGeneration'='1'::jsonb,
  'silent commit returns the occurrence transaction and advanced home generation');
select is((select state||':'||outcome||':'||delivery_disposition||':'||delivery_queue_seq||':'||delivery_home_generation
      ||':'||(published_event is null)::text from atum_private.cloud_occurrences
    where id=(select (r->>'id')::uuid from silent_case)),
  'completed:answered:silent:'||(select r->>'seq' from silent_case)||':1:true',
  'silent commit records answered completion, replay coordinates and no published event');
select is((select state||':'||terminal_reason from atum_private.cloud_agent_queue
    where agent_principal=current_setting('f.agent')::uuid and seq=(select (r->>'seq')::bigint from silent_case)),
  'done:answered','silent commit finishes the queue item as answered');
select is((select count(*) from atum_private.cloud_agent_outbox where queue_seq=(select (r->>'seq')::bigint from silent_case)),
  0::bigint,'silent commit creates no recoverable outbox row');
select is((select generation||':'||parent_generation||':'||(committed_invocation=(select (r->>'id')::uuid from silent_case))::text
    from atum_private.cloud_agent_home where agent_principal=current_setting('f.agent')::uuid),
  '1:0:true','silent commit advances the same durable home pointer as delivered commit');
select is((select count(*) from atum_private.cloud_agent_home_history where agent_principal=current_setting('f.agent')::uuid
    and generation=1),1::bigint,'silent home advancement writes one history row');
select is((select state||':'||settled_model_micro_protons||':'||settled_compute_seconds||':'||settled_outcome
    from atum.cloud_admission_reservations where id=(select (r->>'reservation')::uuid from silent_case)),
  'settled:90:7:answered','silent delivery preserves answered billing and measured usage');
set local role service_role;
select pg_temp.silent((select (r->>'seq')::bigint from silent_case),(select r->>'id' from silent_case),0,pg_temp.home(1)) as silent_replay \gset
select pg_temp.agent_err(jsonb_build_object('operation','commit','seq',(select r->'seq' from silent_case),
  'leaseToken',pg_temp.term(),'leaseGeneration',pg_temp.gen(),'occurrenceId',(select r->>'id' from silent_case),
  'outcome','answered','usage','{"computeSeconds":7}'::jsonb,'expectedGeneration',0,
  'outbox',pg_temp.outbox('27500000-0000-4000-8000-000000000003'))) as silent_to_delivered \gset
reset role;
select is(:'silent_replay'::jsonb,:'silent_result'::jsonb,
  'an exact silent replay returns the original transaction and home generation');
select ok((select count(*) from atum_private.cloud_agent_outbox where queue_seq=(select (r->>'seq')::bigint from silent_case))=0
    and (select count(*) from atum_private.cloud_agent_home_history where agent_principal=current_setting('f.agent')::uuid and generation=1)=1,
  'silent replay duplicates neither outbox nor home history state');
select is(:'silent_to_delivered'::text,'PT409:matrix_conflict:wrong_state',
  'a silent completion cannot replay as delivered');
select throws_ok(format('update atum_private.cloud_occurrences set delivery_queue_seq=null where id=%L',
    (select r->>'id' from silent_case)),'23514',null,
  'a recorded disposition requires both replay coordinates');
select throws_ok(format('update atum_private.cloud_occurrences set published_event=%L where id=%L','$impossible',
    (select r->>'id' from silent_case)),'23514',null,
  'a silent occurrence can never gain a published event');

-- The owner history API exposes the disposition; the controller occurrence projection does too.
select set_config('t.assistant',(select id::text from atum.assistants where owner_principal=current_setting('f.owner')::uuid
    and principal=current_setting('f.agent')::uuid),true);
with created as (
  insert into atum_private.agent_routines(owner,assistant,agent,title,instruction,schedule,timezone,enabled,notifications)
  values(current_setting('f.owner')::uuid,current_setting('t.assistant')::uuid,current_setting('f.agent')::uuid,
    'Silent check','Check only.','{"kind":"daily","hour":8,"minute":0}'::jsonb,'UTC',false,false)
  returning id
) select set_config('t.routine',(select id::text from created),true);
update atum_private.cloud_occurrences set schedule_id=atum_private.agent_routine_schedule_id(current_setting('t.routine')::uuid)
  where id=(select (r->>'id')::uuid from silent_case);
set local role service_role;
select atum.matrix_agent_routine_runs(current_setting('f.owner')::uuid,current_setting('t.assistant')::uuid,
  current_setting('t.routine')::uuid) as runs \gset
select pg_temp.occ('complete',jsonb_build_object('occurrenceId',(select r->>'id' from silent_case),'outcome','answered',
  'usage',jsonb_build_object('computeSeconds',7))) as occurrence_replay \gset
reset role;
select ok((:'runs'::jsonb)->>'profile'='atum.agent-routine-runs/1'
    and (:'runs'::jsonb)->'runs'->0->>'deliveryDisposition'='silent'
    and not ((:'runs'::jsonb)->'runs'->0 ? 'publishedEvent'),
  'routine-run reads distinguish silent completion from not-yet-published delivery');
select is((:'occurrence_replay'::jsonb)->>'deliveryDisposition','silent',
  'the controller occurrence projection exposes the recorded disposition');

-- A non-occurrence cannot use the silent shape even if it substitutes its invocation as occurrenceId.
create temporary table matrix_case on commit drop as select pg_temp.matrix_turn('$matrix-silent') r;
grant select on matrix_case to service_role;
set local role service_role;
select pg_temp.agent_err(jsonb_build_object('operation','commit','seq',(select r->'seq' from matrix_case),
  'leaseToken',pg_temp.term(),'leaseGeneration',pg_temp.gen(),'occurrenceId',(select r->>'id' from matrix_case),
  'outcome','answered','delivery','silent','usage','{"computeSeconds":3}'::jsonb,'expectedGeneration',1)) as matrix_silent \gset
reset role;
select is(:'matrix_silent'::text,'P0001:matrix_invalid:invalid',
  'ordinary Matrix turns cannot use silent occurrence delivery');
select is((select state||':'||dispatched::text from atum_private.cloud_agent_queue
    where agent_principal=current_setting('f.agent')::uuid and seq=(select (r->>'seq')::bigint from matrix_case)),
  'taken:true','the rejected non-occurrence commit leaves its turn for ordinary delivery');
set local role service_role;
select pg_temp.delivered_turn((select (r->>'seq')::bigint from matrix_case),(select r->>'id' from matrix_case),1,
  '27500000-0000-4000-8000-000000000004') as matrix_delivered \gset
reset role;
select ok((:'matrix_delivered'::jsonb)->>'transactionId' is not null,
  'the rejected Matrix turn still commits through the delivered form');

-- The silent completion publishes nothing, so its invocation row must not read as an unpublished
-- (busy) completion until its claim window lapses: that would delay a cloud-to-Mac move.
select ok((select expires_at<=clock_timestamp() from atum.matrix_invocations
    where fence=(select (r->>'id')::uuid from silent_case) and agent=current_setting('f.agent')::uuid),
  'a silent completion ends its invocation claim window at commit');
savepoint activity_check;
-- Neutralise every other unpublished completion so only the silent one can count.
update atum.matrix_invocations set expires_at=clock_timestamp()
  where agent=current_setting('f.agent')::uuid and fence<>(select (r->>'id')::uuid from silent_case);
select pg_temp.activity('cloud') as silent_activity \gset
update atum.matrix_invocations set expires_at=clock_timestamp()+interval '2 minutes'
  where fence=(select (r->>'id')::uuid from silent_case);
select pg_temp.activity('cloud') as unexpired_activity \gset
rollback to activity_check;
select is(:'silent_activity'||'/'||:'unexpired_activity','idle/working',
  'the activity check no longer counts a silent completion as busy (it did while the claim window stayed open)');

-- A refused silent commit changes nothing: the occurrence and queue item stay dispatched, so the
-- controller can fall back to an ordinary delivered commit instead of dropping the run.
create temporary table refused_case on commit drop as select pg_temp.occ_turn('silent-refused') r;
grant select on refused_case to service_role;
set local role service_role;
select pg_temp.agent_err(jsonb_build_object('operation','commit','seq',(select r->'seq' from refused_case),
  'leaseToken',gen_random_uuid(),'leaseGeneration',pg_temp.gen(),'occurrenceId',(select r->>'id' from refused_case),
  'outcome','answered','delivery','silent','usage','{"computeSeconds":3}'::jsonb,'expectedGeneration',1)) as stale_token \gset
select pg_temp.agent_err(jsonb_build_object('operation','commit','seq',(select r->'seq' from refused_case),
  'leaseToken',pg_temp.term(),'leaseGeneration',pg_temp.gen()+1,'occurrenceId',(select r->>'id' from refused_case),
  'outcome','answered','delivery','silent','usage','{"computeSeconds":3}'::jsonb,'expectedGeneration',1)) as stale_lease_generation \gset
select pg_temp.agent_err(jsonb_build_object('operation','commit','seq',(select r->'seq' from refused_case),
  'leaseToken',pg_temp.term(),'leaseGeneration',pg_temp.gen(),'occurrenceId',(select r->>'id' from refused_case),
  'outcome','answered','delivery','silent','usage','{"computeSeconds":3}'::jsonb,'expectedGeneration',5)) as wrong_home_generation \gset
reset role;
select is(:'stale_token'::text,'P0001:matrix_denied:stale_term','a silent commit with a stale lease token is refused');
select is(:'stale_lease_generation'::text,'P0001:matrix_denied:stale_term','a silent commit with a stale lease generation is refused');
select is(:'wrong_home_generation'::text,'PT409:matrix_conflict:stale_generation','a silent commit with the wrong expected home generation is refused');
select is((select o.state||':'||coalesce(o.delivery_disposition,'none')||':'||q.state||':'||q.dispatched::text
    from atum_private.cloud_occurrences o join atum_private.cloud_agent_queue q on q.occurrence_id=o.id
    where o.id=(select (r->>'id')::uuid from refused_case)),
  'dispatched:none:taken:true','refused silent commits leave the occurrence and queue item dispatched');
set local role service_role;
select pg_temp.delivered_occurrence((select (r->>'seq')::bigint from refused_case),(select r->>'id' from refused_case),1,
  '27500000-0000-4000-8000-000000000005') as refused_fallback \gset
reset role;
select ok((:'refused_fallback'::jsonb)->>'transactionId' is not null
    and (select delivery_disposition from atum_private.cloud_occurrences where id=(select (r->>'id')::uuid from refused_case))='delivered',
  'after refused silent commits the controller can still commit the same occurrence as delivered');

-- An occurrence the watchdog already ended uncertain cannot be recommitted silently as answered.
create temporary table ended_case on commit drop as select pg_temp.occ_turn('silent-ended') r;
grant select on ended_case to service_role;
select atum_private.cloud_occurrence_complete(current_setting('f.agent')::uuid,(select (r->>'id')::uuid from ended_case),'uncertain',0);
set local role service_role;
select pg_temp.silent_err((select (r->>'seq')::bigint from ended_case),(select r->>'id' from ended_case),1) as ended_silent \gset
reset role;
select is(:'ended_silent'::text,'PT409:matrix_conflict:wrong_state','a silent commit on an occurrence already ended uncertain is refused');
select is((select o.state||':'||o.outcome||':'||coalesce(o.delivery_disposition,'none')||':'||q.state||':'||q.dispatched::text
    from atum_private.cloud_occurrences o join atum_private.cloud_agent_queue q on q.occurrence_id=o.id
    where o.id=(select (r->>'id')::uuid from ended_case)),
  'completed:uncertain:none:taken:true','the refusal records no disposition and leaves the queue item dispatched for the existing handling');
-- Test housekeeping: close the item so the next case takes its own.
update atum_private.cloud_agent_queue set state='dropped',terminal_reason='test'
  where agent_principal=current_setting('f.agent')::uuid and seq=(select (r->>'seq')::bigint from ended_case);

-- The owner's Stop is the last word.
create temporary table stopped_case on commit drop as select pg_temp.occ_turn('silent-stopped') r;
grant select on stopped_case to service_role;
select atum.cloud_stop_turn(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'!cron:test',
  '$atum-occurrence-'||(select r->>'id' from stopped_case));
set local role service_role;
select pg_temp.silent_err((select (r->>'seq')::bigint from stopped_case),(select r->>'id' from stopped_case),1) as stopped_silent \gset
reset role;
select is(:'stopped_silent'::text,'PT409:matrix_conflict:wrong_state','a silent commit after the owner Stop is refused');
select is((select o.state||':'||coalesce(o.delivery_disposition,'none')||':'||q.state||':'||q.dispatched::text
    from atum_private.cloud_occurrences o join atum_private.cloud_agent_queue q on q.occurrence_id=o.id
    where o.id=(select (r->>'id')::uuid from stopped_case)),
  'dispatched:none:taken:true','the stopped occurrence records no disposition and the item stays dispatched');
update atum_private.cloud_agent_queue set state='dropped',terminal_reason='test'
  where agent_principal=current_setting('f.agent')::uuid and seq=(select (r->>'seq')::bigint from stopped_case);

-- Finally, silent delivery is only for dispatched occurrences.
create temporary table undispatched_case on commit drop as select pg_temp.occ_turn('silent-undispatched',false) r;
grant select on undispatched_case to service_role;
set local role service_role;
select pg_temp.agent_err(jsonb_build_object('operation','commit','seq',(select r->'seq' from undispatched_case),
  'leaseToken',pg_temp.term(),'leaseGeneration',pg_temp.gen(),'occurrenceId',(select r->>'id' from undispatched_case),
  'outcome','answered','delivery','silent','usage','{"computeSeconds":0}'::jsonb,'expectedGeneration',1)) as undispatched_silent \gset
reset role;
select is(:'undispatched_silent'::text,'PT409:matrix_conflict:wrong_state',
  'a taken but undispatched occurrence cannot commit silently');
select ok((select delivery_disposition is null and state='claimed' from atum_private.cloud_occurrences
      where id=(select (r->>'id')::uuid from undispatched_case))
    and not exists(select 1 from atum_private.cloud_agent_outbox where queue_seq=(select (r->>'seq')::bigint from undispatched_case)),
  'the undispatched refusal records neither disposition nor outbox');

-- Rollback boundary: only a silent completion blocks it. The 'delivered' disposition that every
-- ordinary occurrence commit records is replay bookkeeping and is dropped with the columns.
\if :{?down_sql}
\set down `cat :down_sql`
select pg_temp.err(:'down') as down_with_silent \gset
update atum_private.cloud_occurrences set delivery_disposition='delivered' where delivery_disposition='silent';
savepoint rollback_check;
select pg_temp.err(:'down') as down_ordinary \gset
select count(*) as down_columns from information_schema.columns where table_schema='atum_private'
  and table_name='cloud_occurrences' and column_name like 'delivery_%' \gset
rollback to rollback_check;
select is(:'down_with_silent'::text,'P0001:0275 rollback refused: silent completions have been recorded',
  'rollback refuses once a silent completion exists');
select is(:'down_ordinary'::text,'no error','rollback succeeds when only ordinary delivered dispositions exist');
select is(:'down_columns'::bigint,0::bigint,'the rollback drops the delivery columns together with the delivered bookkeeping');
\else
select skip('rollback boundary runs under scripts/test-silent-occurrence-delivery.sh',3);
\endif

select * from finish();
rollback;
