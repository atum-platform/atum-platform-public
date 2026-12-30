begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(12);
\ir ../../scripts/cloud-file-test-fixture.sql

select is((select count(*) from pg_constraint where
    (conrelid='atum.matrix_invocations'::regclass and conname='matrix_invocations_requeues_check'
      and pg_get_constraintdef(oid)='CHECK (((requeues >= 0) AND (requeues <= 100)))')
    or (conrelid='atum_private.cloud_agent_queue'::regclass and conname='cloud_agent_queue_requeues_check'
      and pg_get_constraintdef(oid)='CHECK (((requeues >= 0) AND (requeues <= 100)))')
    or (conrelid='atum_private.cloud_occurrences'::regclass and conname='cloud_occurrences_requeues_check'
      and pg_get_constraintdef(oid)='CHECK (((requeues >= 0) AND (requeues <= 100)))')
    or (conrelid='atum_private.cloud_requeues'::regclass and conname='cloud_requeues_attempt_check'
      and pg_get_constraintdef(oid)='CHECK (((attempt >= 1) AND (attempt <= 100)))')),
  4::bigint,'all four live attempt envelopes have canonical names and the exact 100 limit');
select ok(not exists(select 1 from pg_constraint where
    (conrelid in ('atum.matrix_invocations'::regclass,'atum_private.cloud_agent_queue'::regclass,'atum_private.cloud_occurrences'::regclass)
      and pg_get_constraintdef(oid)='CHECK (((requeues >= 0) AND (requeues <= 2)))')
    or (conrelid='atum_private.cloud_requeues'::regclass
      and pg_get_constraintdef(oid)='CHECK (((attempt >= 1) AND (attempt <= 2)))')),
  'no reviewed attempt-2 preimage remains on a live table after widening');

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
create function pg_temp.inv(p_op text,p_event text,p_extra jsonb default '{}') returns jsonb language sql as $$
  select atum.cloud_controller_invocation('16100000-0000-4000-8000-000000000001',jsonb_build_object(
    'operation',p_op,'executorId',current_setting('f.executor'),'roomId','!rq-age:test','eventId',p_event,'requestHash',repeat('5',64),'protocol',3)||
    case when p_op in ('claim','dispatch') then jsonb_build_object('senderDevice','PHONE4TQ2N','admission','automatic','leaseToken',pg_temp.term()::text)
      else '{}'::jsonb end||p_extra) $$;
create function pg_temp.matrix(p_event text) returns jsonb language sql as $$
  select jsonb_build_object('operation','enqueue','source','matrix','roomId','!rq-age:test','eventId',p_event,'requestHash',repeat('5',64),
    'hashVersion',2,'senderDevice','PHONE4TQ2N','origin','{"kind":"other"}'::jsonb) $$;
create function pg_temp.take() returns jsonb language sql as $$
  select pg_temp.agent(jsonb_build_object('operation','take','leaseToken',pg_temp.term())) $$;
create function pg_temp.requeue(p_seq bigint,p_id text,p_effect text default 'none',p_occurrence boolean default false) returns jsonb language sql as $$
  select pg_temp.agent(jsonb_build_object('operation','requeue','seq',p_seq,'leaseToken',pg_temp.term(),'leaseGeneration',pg_temp.gen(),
    case when p_occurrence then 'occurrenceId' else 'invocationId' end,p_id,'effect',p_effect,'tools','[]'::jsonb)) $$;
create function pg_temp.requeue_err(p_seq bigint,p_id text,p_effect text default 'none',p_occurrence boolean default false) returns text language sql as $$
  select pg_temp.err(format('select pg_temp.requeue(%s,%L,%L,%L)',p_seq,p_id,p_effect,p_occurrence)) $$;
create function pg_temp.turn(p_event text) returns jsonb language plpgsql as $$
declare s jsonb; t jsonb; c jsonb;
begin
  s:=pg_temp.agent(pg_temp.matrix(p_event));
  t:=pg_temp.take();
  if t->'item'->>'seq' is distinct from s->>'seq' then raise exception 'turn(%): wrong queue item',p_event; end if;
  c:=pg_temp.inv('claim',p_event);
  perform pg_temp.inv('dispatch',p_event,jsonb_build_object('invocationId',c->>'invocationId'));
  perform pg_temp.agent(jsonb_build_object('operation','dispatched','seq',(s->>'seq')::bigint,'leaseToken',pg_temp.term(),'invocationId',c->>'invocationId'));
  return jsonb_build_object('seq',(s->>'seq')::bigint,'fence',c->>'invocationId');
end $$;
create function pg_temp.redispatch(p_event text) returns jsonb language plpgsql as $$
declare t jsonb; c jsonb;
begin
  t:=pg_temp.take();
  c:=pg_temp.inv('claim',p_event);
  perform pg_temp.inv('dispatch',p_event,jsonb_build_object('invocationId',c->>'invocationId'));
  perform pg_temp.agent(jsonb_build_object('operation','dispatched','seq',(t->'item'->>'seq')::bigint,'leaseToken',pg_temp.term(),'invocationId',c->>'invocationId'));
  return jsonb_build_object('seq',(t->'item'->>'seq')::bigint,'fence',c->>'invocationId','resume',c->'resume');
end $$;
create function pg_temp.outbox(p_id uuid) returns jsonb language sql as $$
  select jsonb_build_object('outboxId',p_id,'kind','status','statusCode','couldnt_confirm','bodySha256',repeat('0b',32),
    'bodyKey','v1/'||current_setting('f.owner')||'/'||current_setting('f.agent')||'/outbox/'||p_id) $$;
create function pg_temp.abandon(p_seq bigint,p_id uuid) returns jsonb language sql as $$
  select pg_temp.agent(jsonb_build_object('operation','abandon','seq',p_seq,'leaseToken',pg_temp.term(),'leaseGeneration',pg_temp.gen(),
    'reason','failed','outbox',pg_temp.outbox(p_id))) $$;
create function pg_temp.occ(p_op text,p_extra jsonb default '{}') returns jsonb language sql as $$
  select atum.cloud_controller_occurrence('16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
    jsonb_build_object('operation',p_op,'executorId',current_setting('f.executor'),'protocol',3)||
    case when p_op in ('claim','dispatch') then jsonb_build_object('leaseToken',pg_temp.term()::text) else '{}'::jsonb end||p_extra) $$;
create function pg_temp.occ_turn(p_schedule text) returns jsonb language plpgsql as $$
declare c jsonb; s jsonb; t jsonb;
begin
  c:=pg_temp.occ('claim',jsonb_build_object('scheduleId',p_schedule,'occurrenceAt',floor(extract(epoch from clock_timestamp())*1000)::bigint-1000,
    'definitionDigest',repeat('9',64),'catchupWindowMs',1800000,'roomId','!cron:test'));
  s:=pg_temp.agent(jsonb_build_object('operation','enqueue','source','occurrence','occurrenceId',c->>'occurrenceId','origin','{"kind":"schedule"}'::jsonb));
  t:=pg_temp.take();
  if t->'item'->>'seq' is distinct from s->>'seq' then raise exception 'occ_turn(%): wrong queue item',p_schedule; end if;
  perform pg_temp.occ('dispatch',jsonb_build_object('occurrenceId',c->>'occurrenceId'));
  perform pg_temp.agent(jsonb_build_object('operation','dispatched','seq',(s->>'seq')::bigint,'leaseToken',pg_temp.term(),'invocationId',c->>'occurrenceId'));
  return jsonb_build_object('seq',(s->>'seq')::bigint,'id',c->>'occurrenceId');
end $$;

-- Capture only the route inputs before assuming service_role; production receives both from its
-- successful lease response and never reads the private lease tables directly.
select set_config('t.term',(select token::text from atum_private.matrix_executor_leases where agent=current_setting('f.agent')::uuid),true),
  set_config('t.gen',(select generation::text from atum_private.cloud_lease_generations where agent=current_setting('f.agent')::uuid),true);

-- Close the common fixture's open turn so this test can reserve one turn at a time.
select atum.cloud_controller_invocation('16100000-0000-4000-8000-000000000001',jsonb_build_object('operation','complete','executorId',current_setting('f.executor'),
  'protocol',3,'admission','automatic','leaseToken',pg_temp.term()::text,'roomId','!files:test','eventId','$files','requestHash',repeat('a',64),
  'senderDevice','OWNER','invocationId',current_setting('f.invocation'),'outcome','answered','usage',jsonb_build_object('computeSeconds',3)));

-- All calls under test use the same role as the Shell route.
create temporary table n0 on commit drop as select pg_temp.turn('$none-age') r;
select set_config('t.none_seq',(select r->>'seq' from n0),true),set_config('t.none_f0',(select r->>'fence' from n0),true);
set local role service_role;
select pg_temp.requeue(current_setting('t.none_seq')::bigint,current_setting('t.none_f0'))->>'attempt' as none_a1 \gset
select set_config('t.none_f1',pg_temp.redispatch('$none-age')->>'fence',true);
select pg_temp.requeue(current_setting('t.none_seq')::bigint,current_setting('t.none_f1'))->>'attempt' as none_a2 \gset
select set_config('t.none_f2',pg_temp.redispatch('$none-age')->>'fence',true);
select pg_temp.requeue(current_setting('t.none_seq')::bigint,current_setting('t.none_f2'))->>'attempt' as none_a3 \gset
select set_config('t.none_f3',pg_temp.redispatch('$none-age')->>'fence',true);
select atum.cloud_controller_operation('16100000-0000-4000-8000-000000000001',repeat('c',64),'invocations',current_setting('f.executor')::uuid,
  jsonb_build_object('operation','recover','executorId',current_setting('f.executor'),'roomId','!rq-age:test','eventId','$none-age',
    'requestHash',repeat('5',64),'protocol',3))->'resume'->>'attempt' as none_resume \gset
reset role;
select is(:'none_a1'::text,'1','service_role effect-none attempt 1 succeeds');
select is(:'none_a2'::text,'2','service_role effect-none attempt 2 succeeds');
select is(:'none_a3'::text,'3','service_role effect-none attempt 3 succeeds inside the chat age window');
select is((select count(*) from atum_private.cloud_requeues where queue_seq=current_setting('t.none_seq')::bigint),3::bigint,
  'attempt 3 is durably logged');
select is(:'none_resume'::text,'3','the next run receives the widened resume attempt');

-- enqueued_at restarted on every queue wait, but the oldest private log row remains the age anchor.
update atum_private.cloud_requeues set enqueued_at=clock_timestamp()-interval '30 minutes 1 second'
  where queue_seq=current_setting('t.none_seq')::bigint and attempt=1;
set local role service_role;
select pg_temp.requeue_err(current_setting('t.none_seq')::bigint,current_setting('t.none_f3'),'none') as none_expired \gset
select pg_temp.requeue_err(current_setting('t.none_seq')::bigint,current_setting('t.none_f3'),'read_only') as effectful_capped \gset
reset role;
select is(:'none_expired'::text,'PT409:matrix_conflict:wrong_state','service_role effect-none requeue is refused after the 30-minute chat window');
select is(:'effectful_capped'::text,'PT409:matrix_conflict:wrong_state','service_role effectful requeue remains capped after two attempts');
select is((select count(*) from atum_private.cloud_requeues where queue_seq=current_setting('t.none_seq')::bigint),3::bigint,
  'the refused age and effect guards add no log rows');
set local role service_role;
select pg_temp.abandon(current_setting('t.none_seq')::bigint,'25600000-0000-4000-8000-000000000001');
reset role;

-- The same six-minute age is inside chat's 30 minutes but outside a routine's 5 minutes.
create temporary table c6 on commit drop as select pg_temp.turn('$chat-six') r;
update atum_private.cloud_agent_queue set enqueued_at=clock_timestamp()-interval '6 minutes' where seq=(select (r->>'seq')::bigint from c6);
select set_config('t.chat6_seq',(select r->>'seq' from c6),true),set_config('t.chat6_fence',(select r->>'fence' from c6),true);
set local role service_role;
select pg_temp.requeue(current_setting('t.chat6_seq')::bigint,current_setting('t.chat6_fence'))->>'attempt' as chat_six \gset
select set_config('t.chat6_seq',(pg_temp.redispatch('$chat-six')->>'seq'),true);
select pg_temp.abandon(current_setting('t.chat6_seq')::bigint,'25600000-0000-4000-8000-000000000002');
reset role;
select is(:'chat_six'::text,'1','service_role chat effect-none requeue succeeds at six minutes');

create temporary table o6 on commit drop as select pg_temp.occ_turn('routine-six') r;
update atum_private.cloud_agent_queue set enqueued_at=clock_timestamp()-interval '6 minutes' where seq=(select (r->>'seq')::bigint from o6);
select set_config('t.routine6_seq',(select r->>'seq' from o6),true),set_config('t.routine6_id',(select r->>'id' from o6),true);
set local role service_role;
select pg_temp.requeue_err(current_setting('t.routine6_seq')::bigint,current_setting('t.routine6_id'),'none',true) as routine_six \gset
reset role;
select is(:'routine_six'::text,'PT409:matrix_conflict:wrong_state','service_role routine effect-none requeue is refused after five minutes');

select * from finish();
rollback;
