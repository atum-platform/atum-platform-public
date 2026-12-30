begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
create function pg_temp.cost(n integer) returns bigint language sql as $$
 select ledger._usage_price(n,r) from ledger.usage_rates r where revision='cloud_compute@20261102.1'
$$;

\ir ../../scripts/cloud-file-test-fixture.sql
-- 0239: a dispatched cloud turn is put back in the queue (agent `requeue`, atum.agent-home/1.3), the next holder resumes it
-- (`resume` on claim, dispatch, recover and the occurrence), the current term commits an earlier term's dispatched item (adopt) and
-- releases an earlier term's undispatched one. The fixture's agent answers in the cloud; offer 161 grants 3,000 model
-- micro-Protons and 120 compute seconds, and each turn reserves 600 and 60 (one open reservation per agent at a time).
-- The "Verifier fix" sections near the end cover the three gaps found after the first version: the occurrences route completing a put-back
-- occurrence's new run, a spent run the expiry fence had charged (past its deadline) never being given back at a requeue, and the same
-- charge standing for a turn that ended failed or uncertain (a completion, an abandon) after its deadline or after a sweep.
-- The "Muse review round" section covers the 2026-10-18 review: a zombie completing a put-back message's new run through the invocations
-- route, a stale answer to a repeated requeue, the trial credit that has no reversal to honour, and the roles that must reach nothing.
-- The "Muse follow-up" section (M6) covers the same zombie against a put-back OCCURRENCE: its new run's ledger row is keyed by the
-- occurrence's ID and carries no requeue count, so the message guard did not see it.

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text; v_detail text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text,v_detail=pg_exception_detail;
  return v_state||':'||v_msg||coalesce(':'||nullif(v_detail,''),'');
end $$;
create function pg_temp.term() returns uuid language sql as $$
  select token from atum_private.matrix_executor_leases where agent=current_setting('f.agent')::uuid $$;
create function pg_temp.gen() returns bigint language sql as $$
  select generation from atum_private.cloud_lease_generations where agent=current_setting('f.agent')::uuid $$;
create function pg_temp.acquire() returns jsonb language sql as $$
  select atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',jsonb_build_object('operation','acquire','executorId',current_setting('f.executor'),
    'protocol',3,'readiness',jsonb_build_object('runtimeRevision','64d4840438','capabilities','["browser","files","models","shell"]'::jsonb,'definitionRevision',7))) $$;
-- A restart: the old term ends, a new one (a new lease token and generation) begins.
create function pg_temp.rotate() returns uuid language plpgsql as $$
begin
  perform atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',jsonb_build_object('operation','release','executorId',current_setting('f.executor'),
    'protocol',3,'leaseToken',pg_temp.term()));
  perform pg_temp.acquire();
  return pg_temp.term();
end $$;
create function pg_temp.agent(p_input jsonb,p_digest text default repeat('c',64)) returns jsonb language sql as $$
  select atum.cloud_controller_agent('16100000-0000-4000-8000-000000000001',p_digest,current_setting('f.executor')::uuid,
    jsonb_build_object('executorId',current_setting('f.executor'))||p_input) $$;
create function pg_temp.agent_err(p_input jsonb) returns text language sql as $$
  select pg_temp.err(format('select pg_temp.agent(%L)',p_input)) $$;
create function pg_temp.inv(p_op text,p_event text,p_extra jsonb default '{}',p_lease text default null) returns jsonb language sql as $$
  select atum.cloud_controller_invocation('16100000-0000-4000-8000-000000000001',jsonb_build_object(
    'operation',p_op,'executorId',current_setting('f.executor'),'roomId','!rq:test','eventId',p_event,'requestHash',repeat('5',64),
    'senderDevice','PHONE4TQ2N','protocol',3,'admission','automatic','leaseToken',coalesce(p_lease,pg_temp.term()::text))||p_extra) $$;
create function pg_temp.matrix(p_event text) returns jsonb language sql as $$
  select jsonb_build_object('operation','enqueue','source','matrix','roomId','!rq:test','eventId',p_event,'requestHash',repeat('5',64),'hashVersion',2,
    'senderDevice','PHONE4TQ2N','origin','{"kind":"other"}'::jsonb) $$;
create function pg_temp.take() returns jsonb language sql as $$
  select pg_temp.agent(jsonb_build_object('operation','take','leaseToken',pg_temp.term())) $$;
create function pg_temp.outbox(p_id uuid,p_kind text default 'answer',p_status text default null) returns jsonb language sql as $$
  select jsonb_strip_nulls(jsonb_build_object('outboxId',p_id,'kind',p_kind,'statusCode',p_status,'bodySha256',repeat('0b',32),
    'bodyKey','v1/'||current_setting('f.owner')||'/'||current_setting('f.agent')||'/outbox/'||p_id)) $$;
create function pg_temp.commit(p_seq bigint,p_id text,p_expected bigint,p_outbox uuid,p_lease text default null,p_gen bigint default null,p_occurrence boolean default false)
returns jsonb language sql as $$
  select pg_temp.agent(jsonb_build_object('operation','commit','seq',p_seq,'leaseToken',coalesce(p_lease,pg_temp.term()::text),
    'leaseGeneration',coalesce(p_gen,pg_temp.gen()),case when p_occurrence then 'occurrenceId' else 'invocationId' end,p_id,'outcome','answered',
    'usage',jsonb_build_object('computeSeconds',3),'expectedGeneration',p_expected,'outbox',pg_temp.outbox(p_outbox))) $$;
create function pg_temp.requeue(p_seq bigint,p_id text,p_effect text default 'none',p_tools jsonb default '[]',p_occurrence boolean default false,
  p_lease text default null,p_gen bigint default null) returns jsonb language sql as $$
  select pg_temp.agent(jsonb_build_object('operation','requeue','seq',p_seq,'leaseToken',coalesce(p_lease,pg_temp.term()::text),
    'leaseGeneration',coalesce(p_gen,pg_temp.gen()),case when p_occurrence then 'occurrenceId' else 'invocationId' end,p_id,'effect',p_effect,'tools',p_tools)) $$;
create function pg_temp.requeue_err(p_seq bigint,p_id text,p_effect text default 'none',p_tools jsonb default '[]',p_occurrence boolean default false,
  p_lease text default null,p_gen bigint default null) returns text language sql as $$
  select pg_temp.err(format('select pg_temp.requeue(%s,%L,%L,%L,%L,%L,%s)',p_seq,p_id,p_effect,p_tools,p_occurrence,p_lease,coalesce(p_gen::text,'null'))) $$;
-- Keep the model-budget assertions independent of compute pricing: reconcile
-- the real wallet with its separately recorded compute debits and open ceilings.
select set_config('billing.initial_wallet',((ledger._balances(current_setting('f.owner')::uuid)->>'available')::bigint+
 (ledger._balances(current_setting('f.owner')::uuid)->>'held')::bigint)::text,true);
create function pg_temp.avail() returns bigint language sql as $$
 select (ledger._balances(current_setting('f.owner')::uuid)->>'available')::bigint
  +coalesce((select sum(compute_ceiling_micro_protons) from atum.cloud_admission_reservations
    where owner=current_setting('f.owner')::uuid and state='open'),0)
  +coalesce((select sum(charged_micro_protons) from ledger.usage_lines l
    where payer=current_setting('f.owner')::uuid and ledger._usage_line_json(l)->>'reversal' is null),0)
  -current_setting('billing.initial_wallet')::bigint+3000
$$;
create function pg_temp.compute() returns text language sql as $$
 select coalesce((select sum(compute_seconds) from atum.cloud_admission_reservations
  where owner=current_setting('f.owner')::uuid and state='open'),0)::text||':'||
 coalesce((select sum(quantity) from ledger.usage_lines l where payer=current_setting('f.owner')::uuid
  and ledger._usage_line_json(l)->>'reversal' is null),0)::text
$$;
create function pg_temp.ledger(p_event text) returns atum.matrix_invocations language sql as $$
  select i from atum.matrix_invocations i where i.agent=current_setting('f.agent')::uuid and i.room='!rq:test' and i.event=p_event $$;
create function pg_temp.queue(p_seq bigint) returns atum_private.cloud_agent_queue language sql as $$
  select q from atum_private.cloud_agent_queue q where q.agent_principal=current_setting('f.agent')::uuid and q.seq=p_seq $$;
create function pg_temp.res(p_id uuid) returns atum.cloud_admission_reservations language sql as $$
  select r from atum.cloud_admission_reservations r where r.id=p_id $$;
create function pg_temp.token_state(p_token text) returns text language sql as $$
  select atum.cloud_model_grant_check(encode(extensions.digest(p_token,'sha256'),'hex'),'16100000-0000-4000-8000-000000000001',repeat('c',64))->>'state' $$;
-- A message taken, claimed, dispatched and marked dispatched on the agent's current term; returns what the tests need.
create function pg_temp.turn(p_event text) returns jsonb language plpgsql as $$
declare s jsonb; t jsonb; c jsonb; d jsonb;
begin
  s:=pg_temp.agent(pg_temp.matrix(p_event));
  t:=pg_temp.take();
  if t->'item'->>'seq' is distinct from s->>'seq' then raise exception 'turn(%): took %, queued %',p_event,t->'item'->>'seq',s->>'seq'; end if;
  c:=pg_temp.inv('claim',p_event);
  d:=pg_temp.inv('dispatch',p_event,jsonb_build_object('invocationId',c->>'invocationId'));
  perform pg_temp.agent(jsonb_build_object('operation','dispatched','seq',(s->>'seq')::bigint,'leaseToken',pg_temp.term(),'invocationId',c->>'invocationId'));
  return jsonb_build_object('seq',(s->>'seq')::bigint,'fence',c->>'invocationId','token',d->'grants'->'model'->>'token','reservation',d->'budget'->>'reservationId');
end $$;

-- ── Shapes and privileges ──────────────────────────────────────────────────────────────────────
select ok((select relrowsecurity from pg_class where oid='atum_private.cloud_requeues'::regclass)
  and not has_table_privilege('service_role','atum_private.cloud_requeues','SELECT')
  and not has_table_privilege('anon','atum_private.cloud_requeues','SELECT')
  and not has_table_privilege('authenticated','atum_private.cloud_requeues','SELECT')
  and not has_table_privilege('ledger_service','atum_private.cloud_requeues','SELECT'),
  'the requeue log is a private RLS table');
select ok(has_function_privilege('service_role','atum.cloud_controller_agent(uuid,text,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('anon','atum.cloud_controller_agent(uuid,text,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('authenticated','atum.cloud_controller_agent(uuid,text,uuid,jsonb)','EXECUTE')
  and has_function_privilege('service_role','atum.cloud_controller_invocation_result(uuid,uuid,text,text,text,text)','EXECUTE')
  and not has_function_privilege('anon','atum.cloud_controller_invocation_result(uuid,uuid,text,text,text,text)','EXECUTE')
  and not has_function_privilege('service_role','atum.cloud_controller_invocation_pre_0224(uuid,jsonb)','EXECUTE')
  and not has_function_privilege('service_role','atum_private.cloud_controller_occurrence_pre_0226(uuid,text,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('service_role','atum_private.cloud_occurrence_json(atum_private.cloud_occurrences)','EXECUTE'),
  'the replaced bodies keep the privileges they had');
select is((select count(*) from pg_proc p where p.oid in ('atum.cloud_controller_agent(uuid,text,uuid,jsonb)'::regprocedure,
    'atum.cloud_controller_invocation_pre_0224(uuid,jsonb)'::regprocedure,'atum_private.cloud_controller_occurrence_pre_0226(uuid,text,uuid,jsonb)'::regprocedure,
    'atum_private.cloud_occurrence_json(atum_private.cloud_occurrences)'::regprocedure,'atum.cloud_controller_invocation_result(uuid,uuid,text,text,text,text)'::regprocedure)
  and (not p.prosecdef or not exists(select 1 from unnest(coalesce(p.proconfig,'{}')) c where c like 'search_path=pg_catalog%pg_temp'))),0::bigint,
  'all five replaced functions are still security definer and search pg_temp last');
select is((select count(*) from pg_proc p where p.prosrc ilike '%cloud_requeues%' and not p.prosecdef),0::bigint,
  'nothing that touches the log runs as its caller (a missing grant would only show in production)');

-- The fixture's own turn ends (answered), so the agent's one open reservation is free for the turns below.
select atum.cloud_controller_invocation('16100000-0000-4000-8000-000000000001',jsonb_build_object('operation','complete','executorId',current_setting('f.executor'),
  'protocol',3,'admission','automatic','leaseToken',pg_temp.term()::text,'roomId','!files:test','eventId','$files','requestHash',repeat('a',64),
  'senderDevice','OWNER','invocationId',current_setting('f.invocation'),'outcome','answered','usage',jsonb_build_object('computeSeconds',3)));
select is(pg_temp.avail()||'/'||pg_temp.compute(),'3000/0:3','the grant is whole again (3 seconds used)');

-- ══ A message put back, then resumed ════════════════════════════════════════════════════════════
create temporary table a1 on commit drop as select pg_temp.turn('$a1') r;
select set_config('t.a1_fence',(select r->>'fence' from a1),true);
select is(pg_temp.avail()||'/'||pg_temp.compute(),'2400/60:3','the turn holds its 600 and its 60 seconds');
select atum.cloud_admission_model_reserve(((select r->>'reservation' from a1))::uuid,'m-a1','default',300);
select atum.cloud_admission_charge(((select r->>'reservation' from a1))::uuid,'m-a1',120);
select is(pg_temp.token_state((select r->>'token' from a1)),'active','the turn''s model grant is live');
create temporary table a_later on commit drop as select pg_temp.agent(pg_temp.matrix('$a_later')) r;

-- Refusals, none of which changes anything.
select is(pg_temp.requeue_err((select (r->>'seq')::bigint from a1),(select r->>'fence' from a1),'bogus'),'P0001:matrix_invalid:invalid','the effect is one of three');
select is(pg_temp.requeue_err((select (r->>'seq')::bigint from a1),(select r->>'fence' from a1),'none',(select jsonb_agg('t'||n) from generate_series(1,13) n)),
  'P0001:matrix_invalid:invalid','at most twelve tools');
select is(pg_temp.requeue_err((select (r->>'seq')::bigint from a1),(select r->>'fence' from a1),'none','["has space"]'),'P0001:matrix_invalid:invalid','a tool is a name, not text');
select is(pg_temp.requeue_err((select (r->>'seq')::bigint from a1),(select r->>'fence' from a1),'none','[7]'),'P0001:matrix_invalid:invalid','a tool name is a string');
select is(pg_temp.err(format('select pg_temp.agent(%L)',jsonb_build_object('operation','requeue','seq',(select r->'seq' from a1),'leaseToken',pg_temp.term(),
  'leaseGeneration',pg_temp.gen(),'invocationId',(select r->>'fence' from a1),'effect','none','tools','[]'::jsonb,'extra',1))),'P0001:matrix_invalid:invalid','no extra keys');
select is(pg_temp.err(format('select pg_temp.agent(%L)',jsonb_build_object('operation','requeue','seq',(select r->'seq' from a1),'leaseToken',pg_temp.term(),
  'leaseGeneration',pg_temp.gen(),'invocationId',(select r->>'fence' from a1),'occurrenceId',(select r->>'fence' from a1),'effect','none','tools','[]'::jsonb))),
  'P0001:matrix_invalid:invalid','an invocation and an occurrence at once');
select is(pg_temp.err(format('select pg_temp.agent(%L)',jsonb_build_object('operation','requeue','seq',(select r->'seq' from a1),'leaseToken',pg_temp.term(),
  'leaseGeneration',pg_temp.gen(),'effect','none','tools','[]'::jsonb))),'P0001:matrix_invalid:invalid','one of them is required');
select is(pg_temp.err(format('select pg_temp.agent(%L)',jsonb_build_object('operation','requeue','seq',(select r->'seq' from a1),'leaseToken',pg_temp.term(),
  'invocationId',(select r->>'fence' from a1),'effect','none','tools','[]'::jsonb))),'P0001:matrix_invalid:invalid','the lease generation is required');
select is(pg_temp.requeue_err((select (r->>'seq')::bigint from a1),(select r->>'fence' from a1),'none','[]',false,gen_random_uuid()::text),'P0001:matrix_denied:stale_term','the lease token is the current one');
select is(pg_temp.requeue_err((select (r->>'seq')::bigint from a1),(select r->>'fence' from a1),'none','[]',false,null,pg_temp.gen()+1),'P0001:matrix_denied:stale_term','and so is the lease generation');
select is(pg_temp.err(format('select pg_temp.agent(%L,%L)',jsonb_build_object('operation','requeue','seq',(select r->'seq' from a1),'leaseToken',pg_temp.term(),
  'leaseGeneration',pg_temp.gen(),'invocationId',(select r->>'fence' from a1),'effect','none','tools','[]'::jsonb),repeat('f',64))),'P0001:matrix_denied','a stale controller credential requeues nothing');
select is(pg_temp.requeue_err((select (r->>'seq')::bigint from a1),gen_random_uuid()::text),'PT409:matrix_conflict:wrong_state','the item names its own invocation');
select is(pg_temp.requeue_err((select (r->>'seq')::bigint from a_later),gen_random_uuid()::text),'PT409:matrix_conflict:not_taken','a queued item is not taken');
select is(pg_temp.requeue_err(999999,gen_random_uuid()::text),'P0001:matrix_not_found','an unknown item');
select is(pg_temp.avail()||'/'||pg_temp.compute(),'2400/60:3','the refusals moved no money');
select is((select count(*) from atum_private.cloud_requeues),0::bigint,'and wrote no log');

-- The requeue.
create temporary table a1q on commit drop as select pg_temp.requeue((select (r->>'seq')::bigint from a1),(select r->>'fence' from a1),'read_only','["read_file","web_search"]') r;
select is((select r from a1q),jsonb_build_object('seq',(select r->'seq' from a1),'state','queued','attempt',1),'the answer is the item, queued, attempt 1');
select is((select (q).state||':'||(q).dispatched||':'||coalesce((q).invocation_id::text,'-')||':'||(q).requeues||':'||coalesce((q).taken_lease_generation::text,'-')||':'||coalesce((q).taken_lease_token_hash,'-')
  from (select pg_temp.queue((select (r->>'seq')::bigint from a1)) q) s),'queued:false:-:1:-:-','the item is queued again, undispatched, with its lease stamp cleared');
select is((select (l).state||':'||(l).requeues||':'||(l).resume_effect||':'||(l).resume_tools::text||':'||coalesce((l).admission,'-')||':'||coalesce((l).lease_token::text,'-')||':'||coalesce((l).transaction_id::text,'-')
  from (select pg_temp.ledger('$a1') l) s),'claimed:1:read_only:{read_file,web_search}:-:-:-','the ledger row is claimed again with the facts, its admission, lease token and transaction cleared');
select isnt((pg_temp.ledger('$a1')).fence::text,(select r->>'fence' from a1),'under a new fence');
select ok((pg_temp.ledger('$a1')).expires_at<=clock_timestamp(),'with a claim that has already lapsed');
select is((select count(*) from atum_private.cloud_model_grants where invocation=(select (r->>'fence')::uuid from a1)),0::bigint,'the spent run''s model grant is gone');
select is(pg_temp.token_state((select r->>'token' from a1)),'revoked','so its token buys nothing');
select is((select (r).state||':'||(r).settled_model_micro_protons||':'||(r).settled_compute_seconds||':'||(r).settled_outcome||':'||(r).settlement_key
  from (select pg_temp.res((select (r->>'reservation')::uuid from a1)) r) s),'settled:0:0:uncertain:complete:'||(select r->>'fence' from a1),
  'the spent run''s reservation is settled as an uncertain completion (released), under the completion''s own key');
select is((select charged_micro_protons from atum.cloud_admission_model_calls where reservation=(select (r->>'reservation')::uuid from a1)),120::bigint,
  'its billed call row is untouched');
select is(pg_temp.avail()||'/'||pg_temp.compute(),'3000/0:3','the whole 600 and the 60 seconds are back in the grant');
select is((select count(*) from atum_private.cloud_agent_outbox),0::bigint,'no outbox row is minted');
select is((select count(*) from atum_private.cloud_invocation_outcomes where invocation=(select (r->>'fence')::uuid from a1)),0::bigint,'and no outcome is recorded for a run that was not completed');
select is((select attempt||':'||source||':'||effect||':'||tools::text||':'||settled_micro_protons||':'||settled_compute_seconds||':'||settled_outcome||':'||ended_by_server||':'||(spent_id=(select (r->>'fence')::uuid from a1))||':'||(reservation=(select (r->>'reservation')::uuid from a1))
  from atum_private.cloud_requeues),'1:matrix:read_only:{read_file,web_search}:0:0:uncertain:false:true:true','the log row says what was asked and what was settled');
select ok((select enqueued_at from atum_private.cloud_agent_queue where seq=(select (r->>'seq')::bigint from a1))>(select requeued_at-interval '5 seconds' from atum_private.cloud_requeues)
  and (select enqueued_at from atum_private.cloud_requeues)<(select enqueued_at from atum_private.cloud_agent_queue where seq=(select (r->>'seq')::bigint from a1)),
  'the message waits from now (enqueued_at restarts), and the log keeps when it was first queued');
-- A repeat of the applied requeue (its answer was lost) is answered with what was recorded and does nothing more.
select is(pg_temp.requeue((select (r->>'seq')::bigint from a1),(select r->>'fence' from a1),'read_only','["read_file","web_search"]'),(select r from a1q),'a repeat answers with the recorded result');
select is((select requeues from atum_private.cloud_agent_queue where seq=(select (r->>'seq')::bigint from a1))||':'||(select count(*) from atum_private.cloud_requeues),'1:1','and requeues nothing again');
-- The spent fence is dead everywhere.
select is(pg_temp.err(format($q$select pg_temp.inv('complete','$a1',%L)$q$,jsonb_build_object('invocationId',(select r->>'fence' from a1),'outcome','answered','usage',jsonb_build_object('computeSeconds',3)))),
  'P0001:matrix_denied','the spent fence cannot complete');
select is(pg_temp.err(format($q$select pg_temp.inv('published','$a1',%L)$q$,jsonb_build_object('invocationId',(select r->>'fence' from a1),'publishedEvent','$x'))),'P0001:matrix_denied','or publish');
select is(pg_temp.err(format($q$select pg_temp.inv('dispatch','$a1',%L)$q$,jsonb_build_object('invocationId',(select r->>'fence' from a1)))),'P0001:matrix_denied','or dispatch');
select is(pg_temp.err(format('select pg_temp.commit(%s,%L,0,%L)',(select r->>'seq' from a1),(select r->>'fence' from a1),gen_random_uuid())),'PT409:matrix_conflict:not_taken','and the queue will not commit it');
-- A put-back message runs before the one behind it.
create temporary table a1t on commit drop as select pg_temp.take() r;
select is((select r->'item'->'seq' from a1t),(select r->'seq' from a1),'take returns the put-back message first (it keeps its seq)');
select is((select r->'staleItems' from a1t),'[]'::jsonb,'it is not stale: it is this term''s again');
create temporary table a1c on commit drop as select pg_temp.inv('claim','$a1') r;
select is((select r->>'state' from a1c),'claimed','the claim renews the lapsed claim');
select is((select r->'resume' from a1c),'{"attempt":1,"effect":"read_only","tools":["read_file","web_search"]}'::jsonb,'and carries the facts of the spent run');
select isnt((select r->>'invocationId' from a1c),(select r->>'fence' from a1),'under a fence of its own');
select is(atum.cloud_controller_operation('16100000-0000-4000-8000-000000000001',repeat('c',64),'invocations',current_setting('f.executor')::uuid,
  jsonb_build_object('operation','recover','executorId',current_setting('f.executor'),'roomId','!rq:test','eventId','$a1','requestHash',repeat('5',64),'protocol',3))->'resume',
  '{"attempt":1,"effect":"read_only","tools":["read_file","web_search"]}'::jsonb,'recover returns them too');
create temporary table a1d on commit drop as select pg_temp.inv('dispatch','$a1',jsonb_build_object('invocationId',(select r->>'invocationId' from a1c))) r;
select is((select r->'resume'->>'attempt' from a1d),'1','and so does the dispatch');
select is((select r->'budget'->>'ceilingMicroProtons' from a1d),'600','the new run is admitted in full');
select is((select count(*) from atum.cloud_admission_reservations where idempotency_key like 'turn:!rq:test:$a1:%'),2::bigint,'under a reservation of its own (the spent one stays settled)');
select is((select idempotency_key from atum.cloud_admission_reservations where id=(select (r->'budget'->>'reservationId')::uuid from a1d)),
  'turn:!rq:test:$a1:'||current_setting('f.agent')||':r1','keyed by its attempt');
select is(pg_temp.avail()||'/'||pg_temp.compute(),'2400/60:3','and it holds its own 600 and 60');
select is(pg_temp.token_state((select r->'grants'->'model'->>'token' from a1d)),'active','with a live model grant');
select is(pg_temp.agent(jsonb_build_object('operation','dispatched','seq',(select r->'seq' from a1),'leaseToken',pg_temp.term(),'invocationId',(select r->>'invocationId' from a1c))),
  '{"ok":true}'::jsonb,'the queue records the new dispatch');

-- 0256 widens the stored wire envelope while the function keeps effectful runs capped at two.
select throws_ok(format('update atum_private.cloud_agent_queue set requeues=101 where seq=%s',(select r->>'seq' from a1)),'23514',null,'the queue caps the wire attempt at one hundred');
select throws_ok(format('update atum.matrix_invocations set requeues=101 where event=%L','$a1'),'23514',null,'and so does the ledger row');

-- ── Put back again, with the facts that may matter; a third time is refused ───────────────────────
select set_config('t.a1_fence2',(select r->>'invocationId' from a1c),true);
select is((select pg_temp.requeue((select (r->>'seq')::bigint from a1),current_setting('t.a1_fence2'),'side_effect_possible','["write_file"]')->>'attempt'),'2','the second requeue is attempt 2');
select is(pg_temp.avail()||'/'||pg_temp.compute(),'3000/0:3','the second run''s reservation was released too');
select is((select (r).settled_outcome||':'||(r).settled_model_micro_protons from (select pg_temp.res((select (r->'budget'->>'reservationId')::uuid from a1d)) r) s),'uncertain:0','as an uncertain completion');
select is((select count(*) from atum_private.cloud_requeues),2::bigint,'two log rows');
create temporary table a1t2 on commit drop as select pg_temp.take() r;
create temporary table a1c2 on commit drop as select pg_temp.inv('claim','$a1') r;
select is((select r->'resume' from a1c2),'{"attempt":2,"effect":"side_effect_possible","tools":["write_file"]}'::jsonb,'the claim names the latest run''s facts and attempt 2');
create temporary table a1d2 on commit drop as select pg_temp.inv('dispatch','$a1',jsonb_build_object('invocationId',(select r->>'invocationId' from a1c2))) r;
select is((select idempotency_key from atum.cloud_admission_reservations where id=(select (r->'budget'->>'reservationId')::uuid from a1d2)),
  'turn:!rq:test:$a1:'||current_setting('f.agent')||':r2','the third run''s reservation is keyed by attempt 2');
select pg_temp.agent(jsonb_build_object('operation','dispatched','seq',(select r->'seq' from a1),'leaseToken',pg_temp.term(),'invocationId',(select r->>'invocationId' from a1c2)));
select is(pg_temp.requeue_err((select (r->>'seq')::bigint from a1),(select r->>'invocationId' from a1c2),'side_effect_possible','["write_file"]'),
  'PT409:matrix_conflict:wrong_state','a third effectful requeue is refused');
select is(pg_temp.avail()||'/'||pg_temp.compute(),'2400/60:3','and moved nothing: the third run still holds its reservation');
select is((select (r).state from (select pg_temp.res((select (r->'budget'->>'reservationId')::uuid from a1d2)) r) s),'open','which is still open');
-- The third run is answered: charged as an answer, exactly once.
select atum.cloud_admission_model_reserve((select (r->'budget'->>'reservationId')::uuid from a1d2),'m-a1-3','default',300);
select atum.cloud_admission_charge((select (r->'budget'->>'reservationId')::uuid from a1d2),'m-a1-3',90);
select set_config('t.gen0',(select coalesce(generation,0)::text from (select 1) x left join atum_private.cloud_agent_home h on h.agent_principal=current_setting('f.agent')::uuid),true);
create temporary table a1k on commit drop as select pg_temp.commit((select (r->>'seq')::bigint from a1),(select r->>'invocationId' from a1c2),current_setting('t.gen0')::bigint,'18200000-0000-4000-8000-0000000000a1') r;
select is((select (r).state||':'||(r).settled_model_micro_protons||':'||(r).settled_outcome from (select pg_temp.res((select (r->'budget'->>'reservationId')::uuid from a1d2)) r) s),'settled:90:answered',
  'the answer is charged what it cost');
select is(pg_temp.avail()||'/'||pg_temp.compute(),'2910/0:6','and the spent runs cost nothing (only the answered run''s 90 and 3 seconds)');
select is((select state||':'||terminal_reason from atum_private.cloud_agent_queue where seq=(select (r->>'seq')::bigint from a1)),'done:answered','the message is answered once');
select is((select count(*) from atum_private.cloud_agent_outbox where queue_seq=(select (r->>'seq')::bigint from a1)),1::bigint,'with one outbox row');
select is((select r from a1k)->>'transactionId',(pg_temp.ledger('$a1')).transaction_id::text,'whose transaction is the last run''s completion');

-- ══ The owner's Stop is the last word ═══════════════════════════════════════════════════════════
create temporary table s1 on commit drop as select pg_temp.turn('$a_later') r;
select set_config('t.s1_fence',(select r->>'fence' from s1),true);
select atum.cloud_stop_turn(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'!rq:test','$a_later');
select is(pg_temp.requeue_err((select (r->>'seq')::bigint from s1),current_setting('t.s1_fence')),'PT409:matrix_conflict:wrong_state','a message the owner stopped is not put back');
select is(pg_temp.avail()||'/'||pg_temp.compute(),'2310/60:6','and its reservation is untouched (still held)');
create temporary table s1_keep on commit drop as select * from atum_private.cloud_turn_stops where room='!rq:test' and event='$a_later';
delete from atum_private.cloud_turn_stops where room='!rq:test' and event='$a_later';
select is(pg_temp.requeue_err((select (r->>'seq')::bigint from s1),current_setting('t.s1_fence')),'PT409:matrix_conflict:wrong_state','the stop recorded for the invocation alone refuses it');
insert into atum_private.cloud_turn_stops select * from s1_keep;
delete from atum_private.cloud_invocation_stops where invocation=current_setting('t.s1_fence')::uuid;
select is(pg_temp.requeue_err((select (r->>'seq')::bigint from s1),current_setting('t.s1_fence')),'PT409:matrix_conflict:wrong_state','and so does the stop recorded for the room and event alone');
select is((select count(*) from atum_private.cloud_requeues),2::bigint,'no stopped message was logged as put back');
-- The stopped turn ends as it did before: the abandon completes it as uncertain.
select pg_temp.agent(jsonb_build_object('operation','abandon','seq',(select r->'seq' from s1),'leaseToken',pg_temp.term(),'leaseGeneration',pg_temp.gen(),'reason','failed',
  'outbox',pg_temp.outbox('18200000-0000-4000-8000-0000000000a2','status','stopped')));
select is(pg_temp.avail()||'/'||pg_temp.compute(),'2910/0:6','which releases it');

-- ══ A restart: the new term puts back, adopts, and releases what the old term left ══════════════════
create temporary table r1 on commit drop as select pg_temp.turn('$r1') r;
select set_config('t.A_term',pg_temp.term()::text,true); select set_config('t.A_gen',pg_temp.gen()::text,true);
select pg_temp.rotate();
select is(pg_temp.gen(),current_setting('t.A_gen')::bigint+1,'a restart is a new lease term');
create temporary table r1t on commit drop as select pg_temp.take() r;
select is((select r->'stale' from r1t),jsonb_build_array((select r->'seq' from r1)),'the new term sees the dispatched item the old one left');
select is((select r->'staleItems'->0->>'dispatched'||':'||(r->'staleItems'->0->>'invocationId') from r1t),'true:'||(select r->>'fence' from r1),'with its invocation');
select is(pg_temp.requeue_err((select (r->>'seq')::bigint from r1),(select r->>'fence' from r1),'none','[]',false,current_setting('t.A_term'),current_setting('t.A_gen')::bigint),
  'P0001:matrix_denied:stale_term','the old term cannot put it back (its lease is gone)');
select is(pg_temp.requeue_err((select (r->>'seq')::bigint from r1),(select r->>'fence' from r1),'none','[]',false,pg_temp.term()::text,current_setting('t.A_gen')::bigint),
  'P0001:matrix_denied:stale_term','nor can the new token under the old generation');
select is(pg_temp.avail()||'/'||pg_temp.compute(),'2310/60:6','nothing moved');
select is((select pg_temp.requeue((select (r->>'seq')::bigint from r1),(select r->>'fence' from r1))->>'attempt'),'1','the current term puts back what an earlier term took');
select is(pg_temp.avail()||'/'||pg_temp.compute(),'2910/0:6','and the old term''s reservation is released');
select is((select state||':'||dispatched::text from (select (pg_temp.queue((select (r->>'seq')::bigint from r1))).* ) q),'queued:false','it is queued');
select is((select r->'item'->>'seq' from (select pg_temp.take() r) t),(select r->>'seq' from r1),'and taken again by this term');
create temporary table r1c on commit drop as select pg_temp.inv('claim','$r1') r;
select is((select r->'resume' from r1c),'{"attempt":1,"effect":"none","tools":[]}'::jsonb,'the claim carries attempt 1 and effect none (a silent resume)');
create temporary table r1d on commit drop as select pg_temp.inv('dispatch','$r1',jsonb_build_object('invocationId',(select r->>'invocationId' from r1c))) r;
select pg_temp.agent(jsonb_build_object('operation','dispatched','seq',(select r->'seq' from r1),'leaseToken',pg_temp.term(),'invocationId',(select r->>'invocationId' from r1c)));

-- Adopt: another restart while that run is dispatched; the new term commits it.
select set_config('t.B_term',pg_temp.term()::text,true); select set_config('t.B_gen',pg_temp.gen()::text,true);
select pg_temp.rotate();
select is(pg_temp.err(format('select pg_temp.commit(%s,%L,0,%L)',(select r->>'seq' from r1),gen_random_uuid(),gen_random_uuid())),'P0001:matrix_denied:stale_term',
  'a commit that names another invocation is refused as before');
select is(pg_temp.err(format('select pg_temp.commit(%s,%L,0,%L,%L,%s)',(select r->>'seq' from r1),(select r->>'invocationId' from r1c),gen_random_uuid(),
  current_setting('t.B_term'),current_setting('t.B_gen'))),'P0001:matrix_denied:stale_term','the old term''s own commit is refused');
select is(pg_temp.err(format('select pg_temp.commit(%s,%L,0,%L,null,null,true)',(select r->>'seq' from r1),(select r->>'invocationId' from r1c),gen_random_uuid())),
  'P0001:matrix_denied:stale_term','an occurrence''s ID does not adopt a message');
select is(pg_temp.err(format('select pg_temp.agent(%L)',jsonb_build_object('operation','dispatched','seq',(select r->'seq' from r1),'leaseToken',pg_temp.term(),
  'invocationId',(select r->>'invocationId' from r1c)))),'P0001:matrix_denied:stale_term','another term''s item still cannot be marked dispatched by this one');
create temporary table r1k on commit drop as select pg_temp.commit((select (r->>'seq')::bigint from r1),(select r->>'invocationId' from r1c),
  coalesce((select generation from atum_private.cloud_agent_home where agent_principal=current_setting('f.agent')::uuid),0),'18200000-0000-4000-8000-0000000000a3') r;
select ok((select r->>'transactionId' from r1k) ~ '^[0-9a-f-]{36}$','the current term commits the earlier term''s dispatched item');
select is((select state||':'||terminal_reason||':'||taken_lease_generation from atum_private.cloud_agent_queue where seq=(select (r->>'seq')::bigint from r1)),'done:answered:'||pg_temp.gen(),
  'the item is done, stamped with the committing term');
select is((select state from atum.matrix_invocations where fence=(select (r->>'invocationId')::uuid from r1c)),'completed','the ledger completed in the same transaction');
select is((select r from (select pg_temp.commit((select (r->>'seq')::bigint from r1),(select r->>'invocationId' from r1c),
  coalesce((select generation from atum_private.cloud_agent_home where agent_principal=current_setting('f.agent')::uuid),0),'18200000-0000-4000-8000-0000000000a3') r) x),(select r from r1k),
  'a repeated commit returns what was recorded');

-- Release: an item the old term took and never dispatched.
create temporary table r2 on commit drop as select pg_temp.agent(pg_temp.matrix('$r2')) r;
select is(pg_temp.take()->'item'->>'seq',(select r->>'seq' from r2),'a message is taken');
select set_config('t.C_term',pg_temp.term()::text,true);
select pg_temp.rotate();
select is(pg_temp.err(format('select pg_temp.agent(%L)',jsonb_build_object('operation','release','seq',(select r->'seq' from r2),'leaseToken',current_setting('t.C_term')))),
  'P0001:matrix_denied:stale_term','the old term cannot release it');
select is(pg_temp.agent(jsonb_build_object('operation','release','seq',(select r->'seq' from r2),'leaseToken',pg_temp.term())),'{"ok":true}'::jsonb,
  'the new term releases an undispatched item an earlier term took');
select is((pg_temp.queue((select (r->>'seq')::bigint from r2))).state,'queued','it is queued again, whoever took it');
select is(pg_temp.take()->'item'->>'seq',(select r->>'seq' from r2),'and runs on this term');
select is(pg_temp.requeue_err((select (r->>'seq')::bigint from r2),gen_random_uuid()::text),'PT409:matrix_conflict:wrong_state',
  'an item that was taken and never dispatched is released, not put back');
create temporary table r2c on commit drop as select pg_temp.inv('claim','$r2') r;
select is(pg_temp.err(format('select pg_temp.agent(%L)',jsonb_build_object('operation','release','seq',(select r->'seq' from r2),'leaseToken',pg_temp.term()))),'no error',
  'release still works for this term''s own undispatched item');
select pg_temp.take();
select pg_temp.agent(jsonb_build_object('operation','abandon','seq',(select r->'seq' from r2),'leaseToken',pg_temp.term(),'leaseGeneration',pg_temp.gen(),'reason','unfunded',
  'outbox',pg_temp.outbox('18200000-0000-4000-8000-0000000000a4','status','unfunded')));
-- A dispatched item an earlier term took is not releasable (money is in flight): it is put back or abandoned.
create temporary table r3 on commit drop as select pg_temp.turn('$r3') r;
select pg_temp.rotate();
select is(pg_temp.err(format('select pg_temp.agent(%L)',jsonb_build_object('operation','release','seq',(select r->'seq' from r3),'leaseToken',pg_temp.term()))),
  'P0001:matrix_denied:stale_term','an earlier term''s DISPATCHED item cannot be released');
select is((pg_temp.requeue((select (r->>'seq')::bigint from r3),(select r->>'fence' from r3),'read_only','["read_file"]')->>'attempt'),'1','it is put back instead');
select is((pg_temp.queue((select (r->>'seq')::bigint from r3))).state||':'||(pg_temp.queue((select (r->>'seq')::bigint from r3))).requeues,'queued:1','the stale message is queued with one requeue');
-- It is run again and answered.
select is(pg_temp.take()->'item'->>'seq',(select r->>'seq' from r3),'this term takes it');
create temporary table r3c on commit drop as select pg_temp.inv('claim','$r3') r;
create temporary table r3d on commit drop as select pg_temp.inv('dispatch','$r3',jsonb_build_object('invocationId',(select r->>'invocationId' from r3c))) r;
select pg_temp.agent(jsonb_build_object('operation','dispatched','seq',(select r->'seq' from r3),'leaseToken',pg_temp.term(),'invocationId',(select r->>'invocationId' from r3c)));
select is((select r->'resume'->>'effect' from r3d),'read_only','the run is told what the spent one did');
select ok((pg_temp.commit((select (r->>'seq')::bigint from r3),(select r->>'invocationId' from r3c),
  coalesce((select generation from atum_private.cloud_agent_home where agent_principal=current_setting('f.agent')::uuid),0),'18200000-0000-4000-8000-0000000000a5')->>'transactionId') is not null,
  'and answers it');

-- ══ A stalled turn the server's watchdog ended can be put back ══════════════════════════════════
create temporary table w1 on commit drop as select pg_temp.turn('$w1') r;
select ok(atum_private.cloud_watchdog_release_turn((select (r->>'reservation')::uuid from w1),(select (r->>'fence')::uuid from w1)),'the watchdog ends a stalled turn (0238)');
select is((pg_temp.ledger('$w1')).state||':'||((pg_temp.ledger('$w1')).transaction_id is not null),'completed:true','the ledger row is completed as uncertain');
select is((select state||':'||dispatched from (select (pg_temp.queue((select (r->>'seq')::bigint from w1))).* ) q),'taken:true','its queue item is still taken and dispatched');
select is(pg_temp.avail()||'/'||pg_temp.compute(),'2910/0:12','its money was released by the watchdog');
create temporary table w1q on commit drop as select pg_temp.requeue((select (r->>'seq')::bigint from w1),(select r->>'fence' from w1)) r;
select is((select r->>'attempt' from w1q),'1','the server-ended turn is put back');
select is((pg_temp.ledger('$w1')).state||':'||coalesce((pg_temp.ledger('$w1')).transaction_id::text,'-')||':'||(pg_temp.ledger('$w1')).requeues,'claimed:-:1','its ledger row is claimed again, with no transaction');
select is((select count(*) from atum_private.cloud_invocation_outcomes where invocation=(select (r->>'fence')::uuid from w1)),0::bigint,'and the watchdog''s outcome row is gone with the fence it described');
select is((select ended_by_server::text||':'||settled_outcome||':'||settled_micro_protons from atum_private.cloud_requeues where spent_id=(select (r->>'fence')::uuid from w1)),'true:uncertain:0',
  'the log says the server ended it');
select is(pg_temp.avail()||'/'||pg_temp.compute(),'2910/0:12','nothing was settled twice');
select is(pg_temp.take()->'item'->>'seq',(select r->>'seq' from w1),'it runs again');
create temporary table w1c on commit drop as select pg_temp.inv('claim','$w1') r;
select is((select r->'resume'->>'attempt' from w1c),'1','with its resume facts');
create temporary table w1d on commit drop as select pg_temp.inv('dispatch','$w1',jsonb_build_object('invocationId',(select r->>'invocationId' from w1c))) r;
select is((select r->>'state' from w1d),'dispatched','and the agent is not held busy by the spent run');
select pg_temp.agent(jsonb_build_object('operation','dispatched','seq',(select r->'seq' from w1),'leaseToken',pg_temp.term(),'invocationId',(select r->>'invocationId' from w1c)));
select pg_temp.commit((select (r->>'seq')::bigint from w1),(select r->>'invocationId' from w1c),
  coalesce((select generation from atum_private.cloud_agent_home where agent_principal=current_setting('f.agent')::uuid),0),'18200000-0000-4000-8000-0000000000a6');

-- A turn that really finished is not a lost one.
create temporary table w2 on commit drop as select pg_temp.turn('$w2') r;
select pg_temp.inv('complete','$w2',jsonb_build_object('invocationId',(select r->>'fence' from w2),'outcome','answered','usage',jsonb_build_object('computeSeconds',3)));
select is(pg_temp.requeue_err((select (r->>'seq')::bigint from w2),(select r->>'fence' from w2)),'PT409:matrix_conflict:wrong_state','an answered turn is not put back');
select pg_temp.rotate();
create temporary table w3 on commit drop as select pg_temp.turn('$w3') r;
select pg_temp.inv('complete','$w3',jsonb_build_object('invocationId',(select r->>'fence' from w3),'outcome','uncertain','usage',jsonb_build_object('computeSeconds',0)));
insert into atum_private.cloud_agent_outbox(outbox_id,owner_principal,agent_principal,queue_seq,invocation_id,kind,status_code,body_sha256,body_key,transaction_id,home_generation,
    lease_generation,room_id,event_id,state)
  values('18200000-0000-4000-8000-0000000000a7',current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,(select (r->>'seq')::bigint from w3),(select (r->>'fence')::uuid from w3),
    'status','couldnt_confirm',repeat('0b',32),'v1/'||current_setting('f.owner')||'/'||current_setting('f.agent')||'/outbox/18200000-0000-4000-8000-0000000000a7',
    (pg_temp.ledger('$w3')).transaction_id,0,pg_temp.gen(),'!rq:test','$w3','committed');
select is(pg_temp.requeue_err((select (r->>'seq')::bigint from w3),(select r->>'fence' from w3)),'PT409:matrix_conflict:wrong_state',
  'a turn the owner was already told about (an outbox row) is not put back');
select pg_temp.rotate();
create temporary table w4 on commit drop as select pg_temp.turn('$w4') r;
update atum.matrix_invocations set published_event='$somewhere' where fence=(select (r->>'fence')::uuid from w4);
select is(pg_temp.requeue_err((select (r->>'seq')::bigint from w4),(select r->>'fence' from w4)),'PT409:matrix_conflict:wrong_state','nor one with a published event');
select pg_temp.rotate();
select pg_temp.agent(jsonb_build_object('operation','abandon','seq',(select r->'seq' from w4),'leaseToken',pg_temp.term(),'leaseGeneration',pg_temp.gen(),'reason','failed',
  'outbox',pg_temp.outbox('18200000-0000-4000-8000-0000000000a8','status','couldnt_confirm')));

-- ══ Money ═══════════════════════════════════════════════════════════════════════════════════════
select is(pg_temp.avail()||'/'||pg_temp.compute(),'2910/0:18','the grant before the money cases');
-- A model call in flight that was never billed: the spent run is still released, and the gateway's row is left as it was.
create temporary table m1 on commit drop as select pg_temp.turn('$m1') r;
select atum.cloud_admission_model_reserve((select (r->>'reservation')::uuid from m1),'m-m1','default',400);
select is(pg_temp.avail()||'/'||pg_temp.compute(),'2310/60:18','the unbilled call is inside the hold');
select is((pg_temp.requeue((select (r->>'seq')::bigint from m1),(select r->>'fence' from m1),'side_effect_possible','["terminal"]')->>'attempt'),'1','an unbilled call does not block the requeue');
select is(pg_temp.avail()||'/'||pg_temp.compute(),'2910/0:18','the whole hold is released (a spent run that delivered nothing is free)');
select is((select coalesce(charged_micro_protons::text,'null') from atum.cloud_admission_model_calls where reservation=(select (r->>'reservation')::uuid from m1)),'null','and the call row still says unbilled');
-- A reservation somebody already closed (the expiry fence, a legacy settle) stays as it was closed.
select pg_temp.take();
create temporary table m1c on commit drop as select pg_temp.inv('claim','$m1') r;
create temporary table m1d on commit drop as select pg_temp.inv('dispatch','$m1',jsonb_build_object('invocationId',(select r->>'invocationId' from m1c))) r;
select pg_temp.agent(jsonb_build_object('operation','dispatched','seq',(select r->'seq' from m1),'leaseToken',pg_temp.term(),'invocationId',(select r->>'invocationId' from m1c)));
select atum.cloud_admission_settle((select (r->'budget'->>'reservationId')::uuid from m1d),'closed-elsewhere','[]'::jsonb,5);
select is((pg_temp.requeue((select (r->>'seq')::bigint from m1),(select r->>'invocationId' from m1c))->>'attempt'),'2','a reservation already settled does not stop the requeue');
select is((select (r).settlement_key||':'||(r).settled_compute_seconds from (select pg_temp.res((select (r->'budget'->>'reservationId')::uuid from m1d)) r) s),'closed-elsewhere:5','and keeps the way it was closed');
select is((select settled_compute_seconds from atum_private.cloud_requeues where attempt=2 and spent_id<>(select (r->>'fence')::uuid from m1)
  and reservation=(select (r->'budget'->>'reservationId')::uuid from m1d)),5,'the log records that settlement');
select is(pg_temp.avail()||'/'||pg_temp.compute(),'2910/0:23','and the grant is as that closing left it');
select pg_temp.rotate();
-- The message left queued above runs a third time and is answered.
select is(pg_temp.take()->'item'->>'seq',(select r->>'seq' from m1),'the twice put-back message is taken');
create temporary table m1c3 on commit drop as select pg_temp.inv('claim','$m1') r;
select is((select r->'resume'->>'attempt' from m1c3),'2','with attempt 2');
create temporary table m1d3 on commit drop as select pg_temp.inv('dispatch','$m1',jsonb_build_object('invocationId',(select r->>'invocationId' from m1c3))) r;
select pg_temp.agent(jsonb_build_object('operation','dispatched','seq',(select r->'seq' from m1),'leaseToken',pg_temp.term(),'invocationId',(select r->>'invocationId' from m1c3)));
select ok((pg_temp.commit((select (r->>'seq')::bigint from m1),(select r->>'invocationId' from m1c3),
  coalesce((select generation from atum_private.cloud_agent_home where agent_principal=current_setting('f.agent')::uuid),0),'18200000-0000-4000-8000-0000000000a9')->>'transactionId') is not null,
  'and answered');

-- ══ A schedule's occurrence ═════════════════════════════════════════════════════════════════════
create function pg_temp.occ(p_op text,p_extra jsonb default '{}',p_lease text default null) returns jsonb language sql as $$
  select atum.cloud_controller_occurrence('16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
    jsonb_build_object('operation',p_op,'executorId',current_setting('f.executor'),'protocol',3)||
    case when p_op in ('claim','dispatch') then jsonb_build_object('leaseToken',coalesce(p_lease,pg_temp.term()::text)) else '{}'::jsonb end||p_extra) $$;
create function pg_temp.occ_turn(p_schedule text) returns jsonb language plpgsql as $$
declare c jsonb; s jsonb; t jsonb; d jsonb;
begin
  c:=pg_temp.occ('claim',jsonb_build_object('scheduleId',p_schedule,'occurrenceAt',floor(extract(epoch from clock_timestamp())*1000)::bigint-1000,
    'definitionDigest',repeat('9',64),'catchupWindowMs',1800000,'roomId','!cron:test'));
  s:=pg_temp.agent(jsonb_build_object('operation','enqueue','source','occurrence','occurrenceId',c->>'occurrenceId','origin','{"kind":"schedule"}'::jsonb));
  t:=pg_temp.take();
  if t->'item'->>'seq' is distinct from s->>'seq' then raise exception 'occ_turn(%): took %, queued %',p_schedule,t->'item'->>'seq',s->>'seq'; end if;
  d:=pg_temp.occ('dispatch',jsonb_build_object('occurrenceId',c->>'occurrenceId'));
  perform pg_temp.agent(jsonb_build_object('operation','dispatched','seq',(s->>'seq')::bigint,'leaseToken',pg_temp.term(),'invocationId',c->>'occurrenceId'));
  return jsonb_build_object('seq',(s->>'seq')::bigint,'id',c->>'occurrenceId','token',d->'grants'->'model'->>'token','reservation',d->'budget'->>'reservationId');
end $$;
create function pg_temp.occurrence(p_id text) returns atum_private.cloud_occurrences language sql as $$
  select o from atum_private.cloud_occurrences o where o.id=p_id::uuid $$;
create temporary table o1 on commit drop as select pg_temp.occ_turn('o-one') r;
select throws_ok(format('update atum_private.cloud_occurrences set requeues=101 where id=%L',(select r->>'id' from o1)),'23514',null,'the occurrence caps the wire attempt at one hundred');
select throws_ok(format('update atum_private.cloud_occurrences set requeues=1 where id=%L',(select r->>'id' from o1)),'23514',null,'and a requeued occurrence always names its effect');
select is(pg_temp.requeue_err((select (r->>'seq')::bigint from o1),(select r->>'id' from o1)),'PT409:matrix_conflict:wrong_state','an occurrence is named by occurrenceId, not invocationId');
select is(pg_temp.requeue_err((select (r->>'seq')::bigint from o1),gen_random_uuid()::text,'none','[]',true),'PT409:matrix_conflict:wrong_state','and by its own ID');
create temporary table o1q on commit drop as select pg_temp.requeue((select (r->>'seq')::bigint from o1),(select r->>'id' from o1),'read_only','["read_file"]',true) r;
select is((select r from o1q),jsonb_build_object('seq',(select r->'seq' from o1),'state','queued','attempt',1),'the occurrence is put back');
select is((select (o).state||':'||(o).requeues||':'||(o).resume_effect||':'||(o).resume_tools::text||':'||((o).lease_token=pg_temp.term())||':'||((o).reservation is null)||':'||((o).expires_at>clock_timestamp())
  from (select pg_temp.occurrence((select r->>'id' from o1)) o) s),'claimed:1:read_only:{read_file}:true:true:true',
  'claimed again by this term, with the facts, and its claim runs on');
select is((select count(*) from atum.matrix_invocations where fence=(select (r->>'id')::uuid from o1)),0::bigint,'its ledger row is gone (the next dispatch inserts it again)');
select is((select count(*) from atum_private.cloud_model_grants where invocation=(select (r->>'id')::uuid from o1)),0::bigint,'and its model grant');
select is(pg_temp.token_state((select r->>'token' from o1)),'revoked','so the spent run''s token buys nothing');
select is((select (r).state||':'||(r).settled_model_micro_protons||':'||(r).settled_outcome||':'||(r).settlement_key from (select pg_temp.res((select (r->>'reservation')::uuid from o1)) r) s),
  'settled:0:uncertain:complete:'||(select r->>'id' from o1),'its reservation was released as an uncertain completion');
select is((pg_temp.queue((select (r->>'seq')::bigint from o1))).state||':'||(pg_temp.queue((select (r->>'seq')::bigint from o1))).requeues,'queued:1','the item is queued');
select is((select source||':'||attempt||':'||spent_id from atum_private.cloud_requeues where queue_seq=(select (r->>'seq')::bigint from o1)),'occurrence:1:'||(select r->>'id' from o1),'and logged');
select is(pg_temp.requeue((select (r->>'seq')::bigint from o1),(select r->>'id' from o1),'read_only','["read_file"]',true),(select r from o1q),'a repeat answers with the recorded result');
select is((pg_temp.occ('claim',jsonb_build_object('scheduleId','o-one','occurrenceAt',(pg_temp.occurrence((select r->>'id' from o1))).occurrence_at_ms,
  'definitionDigest',repeat('9',64),'catchupWindowMs',1800000,'roomId','!cron:test')))->'resume'->>'attempt','1','the occurrence''s own responses carry resume');
select is(pg_temp.take()->'item'->>'seq',(select r->>'seq' from o1),'it is taken again');
create temporary table o1d on commit drop as select pg_temp.occ('dispatch',jsonb_build_object('occurrenceId',(select r->>'id' from o1))) r;
select is((select r->>'state' from o1d),'dispatched','the dispatch admits it again');
select is((select r->'resume' from o1d),'{"attempt":1,"effect":"read_only","tools":["read_file"]}'::jsonb,'and says what the spent run did');
select is((select idempotency_key from atum.cloud_admission_reservations where id=(select (r->'budget'->>'reservationId')::uuid from o1d)),'occurrence:'||(select r->>'id' from o1)||':r1',
  'under a reservation key of its own attempt');
select is(pg_temp.token_state((select r->'grants'->'model'->>'token' from o1d)),'active','with a live model grant');
select is((select state from atum.matrix_invocations where fence=(select (r->>'id')::uuid from o1)),'dispatched','and its ledger row is dispatched again');
select pg_temp.agent(jsonb_build_object('operation','dispatched','seq',(select r->'seq' from o1),'leaseToken',pg_temp.term(),'invocationId',(select r->>'id' from o1)));
select is((pg_temp.requeue((select (r->>'seq')::bigint from o1),(select r->>'id' from o1),'none','[]',true)->>'attempt'),'2','a second requeue is attempt 2');
select pg_temp.take();
create temporary table o1d2 on commit drop as select pg_temp.occ('dispatch',jsonb_build_object('occurrenceId',(select r->>'id' from o1))) r;
select is((select idempotency_key from atum.cloud_admission_reservations where id=(select (r->'budget'->>'reservationId')::uuid from o1d2)),'occurrence:'||(select r->>'id' from o1)||':r2','keyed by attempt 2');
select pg_temp.agent(jsonb_build_object('operation','dispatched','seq',(select r->'seq' from o1),'leaseToken',pg_temp.term(),'invocationId',(select r->>'id' from o1)));
select is(pg_temp.requeue_err((select (r->>'seq')::bigint from o1),(select r->>'id' from o1),'read_only','["read_file"]',true),
  'PT409:matrix_conflict:wrong_state','a third effectful occurrence requeue is refused');
select ok((pg_temp.commit((select (r->>'seq')::bigint from o1),(select r->>'id' from o1),
  coalesce((select generation from atum_private.cloud_agent_home where agent_principal=current_setting('f.agent')::uuid),0),'18200000-0000-4000-8000-0000000000b1',null,null,true)->>'transactionId') is not null,
  'the third run is answered');
select is((pg_temp.occurrence((select r->>'id' from o1))).state||':'||(pg_temp.occurrence((select r->>'id' from o1))).outcome,'completed:answered','the occurrence completed once');
select is((select count(*) from atum_private.cloud_requeues where queue_seq=(select (r->>'seq')::bigint from o1)),2::bigint,'two requeues were logged for it');

-- The owner's Stop.
create temporary table o2 on commit drop as select pg_temp.occ_turn('o-two') r;
select atum.cloud_stop_turn(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'!cron:test','$atum-occurrence-'||(select r->>'id' from o2));
select is(pg_temp.requeue_err((select (r->>'seq')::bigint from o2),(select r->>'id' from o2),'none','[]',true),'PT409:matrix_conflict:wrong_state','a stopped occurrence is not put back');
select pg_temp.agent(jsonb_build_object('operation','abandon','seq',(select r->'seq' from o2),'leaseToken',pg_temp.term(),'leaseGeneration',pg_temp.gen(),'reason','failed',
  'outbox',pg_temp.outbox('18200000-0000-4000-8000-0000000000b3','status','stopped')));

-- A restart: the new term adopts a finished occurrence and puts back an unfinished one.
create temporary table o3 on commit drop as select pg_temp.occ_turn('o-three') r;
select pg_temp.rotate();
select ok((pg_temp.commit((select (r->>'seq')::bigint from o3),(select r->>'id' from o3),
  coalesce((select generation from atum_private.cloud_agent_home where agent_principal=current_setting('f.agent')::uuid),0),'18200000-0000-4000-8000-0000000000b2',null,null,true)->>'transactionId') is not null,
  'the new term commits the old term''s dispatched occurrence');
select is((pg_temp.occurrence((select r->>'id' from o3))).state,'completed','which completes');
create temporary table o4 on commit drop as select pg_temp.occ_turn('o-four') r;
select pg_temp.rotate();
select is((pg_temp.requeue((select (r->>'seq')::bigint from o4),(select r->>'id' from o4),'none','[]',true)->>'attempt'),'1','the new term puts back the old term''s occurrence');
select is((pg_temp.occurrence((select r->>'id' from o4))).lease_token,pg_temp.term(),'claimed by the term that put it back');
select pg_temp.take();
select is((pg_temp.occ('dispatch',jsonb_build_object('occurrenceId',(select r->>'id' from o4))))->>'state','dispatched','which can dispatch it');
-- (o4 runs and is answered, so the agent is free again.)
select pg_temp.agent(jsonb_build_object('operation','dispatched','seq',(select r->'seq' from o4),'leaseToken',pg_temp.term(),'invocationId',(select r->>'id' from o4)));
select pg_temp.commit((select (r->>'seq')::bigint from o4),(select r->>'id' from o4),
  coalesce((select generation from atum_private.cloud_agent_home where agent_principal=current_setting('f.agent')::uuid),0),'18200000-0000-4000-8000-0000000000b4',null,null,true);

-- A put-back occurrence is not a missed start, and any term that takes it may dispatch it.
create temporary table o5 on commit drop as select pg_temp.occ_turn('o-five') r;
select pg_temp.requeue((select (r->>'seq')::bigint from o5),(select r->>'id' from o5),'none','[]',true);
update atum_private.cloud_occurrences set occurrence_at_ms=occurrence_at_ms-86400000,expires_at=clock_timestamp()-interval '1 minute' where id=(select (r->>'id')::uuid from o5);
select pg_temp.rotate();
select pg_temp.take();
select is((pg_temp.occ('dispatch',jsonb_build_object('occurrenceId',(select r->>'id' from o5))))->>'state','dispatched',
  'a put-back occurrence is dispatched by the next term even after its window and its claim have lapsed');
select pg_temp.agent(jsonb_build_object('operation','dispatched','seq',(select r->'seq' from o5),'leaseToken',pg_temp.term(),'invocationId',(select r->>'id' from o5)));
select pg_temp.commit((select (r->>'seq')::bigint from o5),(select r->>'id' from o5),
  coalesce((select generation from atum_private.cloud_agent_home where agent_principal=current_setting('f.agent')::uuid),0),'18200000-0000-4000-8000-0000000000b5',null,null,true);
-- Control: the same lapse on an occurrence that was never put back is the missed start it always was.
create temporary table o6c on commit drop as select pg_temp.occ('claim',jsonb_build_object('scheduleId','o-six','occurrenceAt',floor(extract(epoch from clock_timestamp())*1000)::bigint-1000,
  'definitionDigest',repeat('9',64),'catchupWindowMs',1800000,'roomId','!cron:test')) r;
create temporary table o6 on commit drop as select pg_temp.agent(jsonb_build_object('operation','enqueue','source','occurrence','occurrenceId',(select r->>'occurrenceId' from o6c),
  'origin','{"kind":"schedule"}'::jsonb)) r;
select pg_temp.take();
select is(pg_temp.requeue_err((select (r->>'seq')::bigint from o6),(select r->>'occurrenceId' from o6c),'none','[]',true),'PT409:matrix_conflict:wrong_state',
  'an occurrence that was taken and never dispatched is not put back (its ID is on the item from the start)');
update atum_private.cloud_occurrences set occurrence_at_ms=occurrence_at_ms-86400000,expires_at=clock_timestamp()-interval '1 minute' where id=(select (r->>'occurrenceId')::uuid from o6c);
select is((pg_temp.occ('dispatch',jsonb_build_object('occurrenceId',(select r->>'occurrenceId' from o6c))))->>'skipReason','missed','whereas a never-put-back one is still skipped as missed');
select pg_temp.agent(jsonb_build_object('operation','abandon','seq',(select r->'seq' from o6),'leaseToken',pg_temp.term(),'leaseGeneration',pg_temp.gen(),'reason','unsupported',
  'outbox',pg_temp.outbox('18200000-0000-4000-8000-0000000000b6','status','failed')));

-- ══ A named-agent task is put back like a message ═══════════════════════════════════════════════
select atum.matrix_human_user_record(current_setting('f.owner')::uuid,'https://authority.test/','01JDRVCMPNXQ7R8S9T0V2W3X4Y','@owner:authority.test');
create temporary table task_origin_begin on commit drop as select atum.matrix_agent_create_begin(current_setting('f.owner')::uuid,'12390000-0000-4000-8000-000000000001','Task Origin') r;
create temporary table task_origin on commit drop as select atum.matrix_agent_create_finish(current_setting('f.owner')::uuid,'12390000-0000-4000-8000-000000000001',
  'https://authority.test/','task-origin','@'||(r->>'username')||':authority.test') r from task_origin_begin;
select set_config('t.origin',(select r->'agent'->>'principal' from task_origin),true);
select set_config('t.origin_user',(select r->'agent'->>'matrixUser' from task_origin),true);
update atum.assistants set is_default=false,display_name='Former Main' where principal=current_setting('f.agent')::uuid;
update atum.assistants set is_default=true where principal=current_setting('t.origin')::uuid;
create temporary table task_binding on commit drop as
  select jsonb_build_object('v',1,'task_id','12390000-0000-4000-8000-000000000002','owner','@owner:authority.test','origin_principal',current_setting('t.origin'),
    'origin_user',current_setting('t.origin_user'),'target_principal',current_setting('f.agent'),'target_user','@file-agent:authority.test',
    'main_principal',current_setting('t.origin'),'main_user',current_setting('t.origin_user'),'created_at',created_at,'expires_at',created_at+900000) binding
  from (select floor(extract(epoch from clock_timestamp())*1000)::bigint created_at) clock;
create function pg_temp.tinv(p_op text,p_extra jsonb default '{}') returns jsonb language sql as $$
  select atum.cloud_controller_invocation('16100000-0000-4000-8000-000000000001',jsonb_build_object('operation',p_op,'executorId',current_setting('f.executor'),
    'roomId','!agent-task:test','eventId','$task-req','requestHash',repeat('b',64),'senderDevice','agent:'||current_setting('t.origin'),'protocol',3,'admission','automatic',
    'leaseToken',pg_temp.term()::text,'task',(select binding from task_binding))||p_extra) $$;
create temporary table tq on commit drop as select pg_temp.agent(jsonb_build_object('operation','enqueue','source','matrix','roomId','!agent-task:test','eventId','$task-req',
  'requestHash',repeat('b',64),'hashVersion',2,'senderDevice','agent:'||current_setting('t.origin'),'origin','{"kind":"other"}'::jsonb)) r;
select is(pg_temp.take()->'item'->>'seq',(select r->>'seq' from tq),'the task is taken');
create temporary table tc on commit drop as select pg_temp.tinv('claim') r;
create temporary table td on commit drop as select pg_temp.tinv('dispatch',jsonb_build_object('invocationId',(select r->>'invocationId' from tc))) r;
select pg_temp.agent(jsonb_build_object('operation','dispatched','seq',(select r->'seq' from tq),'leaseToken',pg_temp.term(),'invocationId',(select r->>'invocationId' from tc)));
select is((select (r).subject->>'kind' from (select pg_temp.res((select (r->'budget'->>'reservationId')::uuid from td)) r) s),'agent-task','it is admitted as an agent task');
select is((pg_temp.requeue((select (r->>'seq')::bigint from tq),(select r->>'invocationId' from tc),'none','[]')->>'attempt'),'1','a task is put back');
select is((select (l).task_id::text||':'||(l).state||':'||(l).requeues from (select i l from atum.matrix_invocations i where i.event='$task-req') s),'12390000-0000-4000-8000-000000000002:claimed:1',
  'its ledger row keeps the task and is claimed again');
select pg_temp.take();
create temporary table tc2 on commit drop as select pg_temp.tinv('claim') r;
select is((select r->>'state'||':'||(r->'resume'->>'attempt')||':'||(r->>'capability') from tc2),'claimed:1:agent-task','the task''s claim carries resume');
create temporary table td2 on commit drop as select pg_temp.tinv('dispatch',jsonb_build_object('invocationId',(select r->>'invocationId' from tc2))) r;
select is((select idempotency_key from atum.cloud_admission_reservations where id=(select (r->'budget'->>'reservationId')::uuid from td2)),
  'agent-task:12390000-0000-4000-8000-000000000002:'||current_setting('f.agent')||':r1','and is admitted under a key of its own attempt');
select pg_temp.agent(jsonb_build_object('operation','dispatched','seq',(select r->'seq' from tq),'leaseToken',pg_temp.term(),'invocationId',(select r->>'invocationId' from tc2)));
select ok((pg_temp.commit((select (r->>'seq')::bigint from tq),(select r->>'invocationId' from tc2),
  coalesce((select generation from atum_private.cloud_agent_home where agent_principal=current_setting('f.agent')::uuid),0),'18200000-0000-4000-8000-0000000000b7')->>'transactionId') is not null,
  'and answered');

-- ══ Verifier fix 1: the occurrences route cannot complete a put-back occurrence's new run ═════════
-- That route's `complete` carries no lease, and an occurrence keeps its ID across a requeue: a process of an earlier term (or anyone with
-- the controller's credential and the executor ID) could end the NEW run as `failed`, release its money, and let the current term's answer
-- go out free. A put-back occurrence is completed only by the agent home's `commit` (lease token, lease generation and queue item).
create function pg_temp.occ_complete(p_id text,p_outcome text) returns jsonb language sql as $$
  select pg_temp.occ('complete',jsonb_build_object('occurrenceId',p_id,'outcome',p_outcome,'usage',jsonb_build_object('computeSeconds',0))) $$;
create function pg_temp.home() returns bigint language sql as $$
  select coalesce((select generation from atum_private.cloud_agent_home where agent_principal=current_setting('f.agent')::uuid),0) $$;
create function pg_temp.settled(p_res uuid) returns text language sql as $$
  select state||':'||coalesce(settled_model_micro_protons::text,'-')||':'||coalesce(settled_compute_seconds::text,'-')||':'||coalesce(settled_outcome,'-')||':'||coalesce(settlement_key,'-')
  from atum.cloud_admission_reservations where id=p_res $$;
create function pg_temp.call(p_res uuid,p_key text,p_ceiling bigint,p_charge bigint default null) returns void language plpgsql as $$
begin
  perform atum.cloud_admission_model_reserve(p_res,p_key,'default',p_ceiling);
  if p_charge is not null then perform atum.cloud_admission_charge(p_res,p_key,p_charge); end if;
end $$;
create temporary table z1 on commit drop as select pg_temp.occ_turn('o-zombie') r;
select pg_temp.requeue((select (r->>'seq')::bigint from z1),(select r->>'id' from z1),'none','[]',true);
select pg_temp.take();
create temporary table z1d on commit drop as select pg_temp.occ('dispatch',jsonb_build_object('occurrenceId',(select r->>'id' from z1))) r;
select pg_temp.agent(jsonb_build_object('operation','dispatched','seq',(select r->'seq' from z1),'leaseToken',pg_temp.term(),'invocationId',(select r->>'id' from z1)));
select pg_temp.call((select (r->'budget'->>'reservationId')::uuid from z1d),'m-z1',300,90);
select set_config('t.z1_avail',pg_temp.avail()::text,true);
select is((select (o).state||':'||(o).requeues from (select pg_temp.occurrence((select r->>'id' from z1)) o) s),'dispatched:1','the put-back occurrence is on its second attempt');
select is(pg_temp.err(format($q$select pg_temp.occ_complete(%L,'failed')$q$,(select r->>'id' from z1))),'P0001:matrix_denied:wrong_state',
  'the occurrences route refuses to complete it: a zombie cannot end the new run as failed');
select is(pg_temp.err(format($q$select pg_temp.occ_complete(%L,'answered')$q$,(select r->>'id' from z1))),'P0001:matrix_denied:wrong_state','nor as answered');
select is((select (o).state||':'||coalesce((o).outcome,'-') from (select pg_temp.occurrence((select r->>'id' from z1)) o) s)||'/'||pg_temp.settled((select (r->'budget'->>'reservationId')::uuid from z1d))
  ||'/'||pg_temp.avail(),'dispatched:-/open:-:-:-:-/'||current_setting('t.z1_avail'),'the occurrence is still dispatched, its reservation open and its money held');
create temporary table z1k on commit drop as select pg_temp.commit((select (r->>'seq')::bigint from z1),(select r->>'id' from z1),pg_temp.home(),'18200000-0000-4000-8000-0000000000d0',null,null,true) r;
select is(pg_temp.settled((select (r->'budget'->>'reservationId')::uuid from z1d)),'settled:90:3:answered:complete:'||(select r->>'id' from z1),
  'the current term''s commit delivers the answer and it is charged what it cost (not released by a zombie first)');
select is(pg_temp.occ_complete((select r->>'id' from z1),'failed')->>'outcome','answered','a replay of the completion answers with what was recorded and changes nothing');
-- Control: an occurrence that was never put back is completed through the route as before.
create temporary table z2 on commit drop as select pg_temp.occ_turn('o-control') r;
select is(pg_temp.occ_complete((select r->>'id' from z2),'answered')->>'state','completed','a never-put-back occurrence is still completed through the route');
select pg_temp.commit((select (r->>'seq')::bigint from z2),(select r->>'id' from z2),pg_temp.home(),'18200000-0000-4000-8000-0000000000d1',null,null,true);

-- ══ Verifier fix 2: a spent run the expiry fence charged is given back ═══════════════════════════
-- The policy's compute window is 1,800 s in production, so a restart after an outage finds the spent run past its deadline: either a sweeper
-- (production runs the expiry job every minute, and every admission of the owner runs it too) has closed it with the expiry fence, which charges the unbilled calls at their ceilings and the whole compute
-- hold, or the settle inside `requeue` meets the deadline and takes that branch. Left charged, the owner would pay for the run that delivered
-- nothing and again for its re-run.
update ledger.cloud_trial_grants set compute_total=1200 where owner=current_setting('f.owner')::uuid;   -- the fixture's 120 s went to the cases above
create function pg_temp.past(p_res uuid) returns void language sql as $$
  update atum.cloud_admission_reservations set expires_at=clock_timestamp()-interval '1 second' where id=p_res $$;
create function pg_temp.used() returns integer language sql as $$
  select split_part(pg_temp.compute(),':',2)::integer $$;
create function pg_temp.broken() returns bigint language sql as $$ select count(*) from ledger.check_invariants() where not ok $$;
create function pg_temp.money() returns text language sql as $$ select pg_temp.avail()||'/'||pg_temp.used() $$;
create function pg_temp.credit_ops(p_res uuid) returns bigint language sql as $$
  select count(*) from ledger.operations where kind='cloud_admission_settle' and idempotency_key='cloud-credit:'||p_res::text $$;
-- The put-back message runs again and is answered (one billed call of p_charge, 3 seconds); returns its reservation's settlement.
create function pg_temp.rerun(p_event text,p_outbox uuid,p_charge bigint) returns text language plpgsql as $$
declare t jsonb; c jsonb; d jsonb; v_seq bigint;
begin
  t:=pg_temp.take(); v_seq:=(t->'item'->>'seq')::bigint;
  c:=pg_temp.inv('claim',p_event);
  d:=pg_temp.inv('dispatch',p_event,jsonb_build_object('invocationId',c->>'invocationId'));
  perform pg_temp.agent(jsonb_build_object('operation','dispatched','seq',v_seq,'leaseToken',pg_temp.term(),'invocationId',c->>'invocationId'));
  perform pg_temp.call((d->'budget'->>'reservationId')::uuid,'m-'||p_event,300,p_charge);
  perform pg_temp.commit(v_seq,c->>'invocationId',pg_temp.home(),p_outbox);
  return pg_temp.settled((d->'budget'->>'reservationId')::uuid);
end $$;

-- A. A sweeper closed the spent run's reservation before the requeue arrived.
select set_config('t.e1_money',pg_temp.money(),true);
select set_config('t.e1_avail',pg_temp.avail()::text,true);
select set_config('t.e1_used',pg_temp.used()::text,true);
create temporary table e1 on commit drop as select pg_temp.turn('$e1') r;
select pg_temp.call((select (r->>'reservation')::uuid from e1),'m-e1a',300,120);
select pg_temp.call((select (r->>'reservation')::uuid from e1),'m-e1b',200);
select pg_temp.past((select (r->>'reservation')::uuid from e1));
select is(atum_private.cloud_admission_expire_owner(current_setting('f.owner')::uuid,10),1,'a sweeper closes the spent run''s reservation after its deadline');
select is(pg_temp.settled((select (r->>'reservation')::uuid from e1)),'settled:320:60:-:expiry:'||(select r->>'reservation' from e1),
  'the fence charged the billed call, the unbilled one at its ceiling, and the whole compute hold');
select is(pg_temp.money(),(current_setting('t.e1_avail')::bigint-320)||'/'||(current_setting('t.e1_used')::integer+60),'so the run that delivered nothing has cost 320 and 60 seconds');
select is((pg_temp.requeue((select (r->>'seq')::bigint from e1),(select r->>'fence' from e1),'read_only','["read_file"]')->>'attempt'),'1','the requeue is accepted');
select is(pg_temp.money(),current_setting('t.e1_money'),'and gives all of it back (a turn that is put back costs nothing, as 0238 says)');
select is((select settled_micro_protons||':'||settled_compute_seconds||':'||credited_micro_protons||':'||credited_compute_seconds from atum_private.cloud_requeues
  where spent_id=(select (r->>'fence')::uuid from e1)),'320:60:'||(320+pg_temp.cost(60))||':60','the log says what the fence settled and what was credited back');
select is(pg_temp.credit_ops((select (r->>'reservation')::uuid from e1)),1::bigint,'the credit is one ledger operation, named after the reservation');
select throws_ok($$insert into atum_private.cloud_requeues(owner,agent,queue_seq,source,room,event,spent_id,attempt,effect,reservation,enqueued_at)
    select owner,agent,queue_seq+100000,source,room,event,gen_random_uuid(),1,effect,reservation,enqueued_at from atum_private.cloud_requeues
    where spent_id=(select (r->>'fence')::uuid from e1)$$,'23505',null,'a reservation is put back once: a second log row for it is refused');
select is(pg_temp.settled((select (r->>'reservation')::uuid from e1)),'settled:320:60:-:expiry:'||(select r->>'reservation' from e1),'the reservation keeps what the fence settled');
select is(pg_temp.broken(),0::bigint,'every ledger invariant holds');
select is(atum_private.cloud_requeue_credit((select (r->>'reservation')::uuid from e1)),jsonb_build_object('creditedMicroProtons',320+pg_temp.cost(60),'creditedComputeSeconds',60),'crediting it again answers with the credit recorded');
select is(pg_temp.money()||'/'||pg_temp.credit_ops((select (r->>'reservation')::uuid from e1)),current_setting('t.e1_money')||'/1','and moves nothing');
select ok(pg_temp.rerun('$e1','18200000-0000-4000-8000-0000000000d2',90) ~ '^settled:90:3:answered:complete:','the message runs again and is answered');
select is(pg_temp.money(),(current_setting('t.e1_avail')::bigint-90)||'/'||(current_setting('t.e1_used')::integer+3),'one answer cost 90 and 3 seconds: nothing for the run before it');
select is(pg_temp.broken(),0::bigint,'every ledger invariant still holds');

-- B. Nobody swept it: the settle inside the requeue meets the deadline.
select set_config('t.e2_money',pg_temp.money(),true);
select set_config('t.e2_avail',pg_temp.avail()::text,true);
select set_config('t.e2_used',pg_temp.used()::text,true);
create temporary table e2 on commit drop as select pg_temp.turn('$e2') r;
select pg_temp.call((select (r->>'reservation')::uuid from e2),'m-e2a',300,120);
select pg_temp.call((select (r->>'reservation')::uuid from e2),'m-e2b',200);
select pg_temp.past((select (r->>'reservation')::uuid from e2));
select is(pg_temp.settled((select (r->>'reservation')::uuid from e2)),'open:-:-:-:-','the reservation is past its deadline and still open');
select is((pg_temp.requeue((select (r->>'seq')::bigint from e2),(select r->>'fence' from e2))->>'attempt'),'1','the requeue is accepted');
select is(pg_temp.money(),current_setting('t.e2_money'),'and the run that delivered nothing costs nothing');
select is(pg_temp.settled((select (r->>'reservation')::uuid from e2)),'settled:320:60:-:expiry:'||(select r->>'reservation' from e2),'(the settle took the expiry branch)');
select is((select credited_micro_protons||':'||credited_compute_seconds from atum_private.cloud_requeues where spent_id=(select (r->>'fence')::uuid from e2)),(320+pg_temp.cost(60))||':60','and the log says what was given back');
select ok(pg_temp.rerun('$e2','18200000-0000-4000-8000-0000000000d3',90) ~ '^settled:90:3:answered:complete:','it runs again and is answered');
select is(pg_temp.money(),(current_setting('t.e2_avail')::bigint-90)||'/'||(current_setting('t.e2_used')::integer+3),'for the price of one answer');
select is(pg_temp.broken(),0::bigint,'every ledger invariant holds');

-- C. An answer that reached the room is never credited (not reachable through a requeue, which refuses a published turn; the credit asks anyway).
select set_config('t.e3_money',pg_temp.money(),true);
create temporary table e3 on commit drop as select pg_temp.turn('$e3') r;
select pg_temp.call((select (r->>'reservation')::uuid from e3),'m-e3a',300,120);
select pg_temp.call((select (r->>'reservation')::uuid from e3),'m-e3b',200);
select pg_temp.past((select (r->>'reservation')::uuid from e3));
select atum_private.cloud_admission_expire_owner(current_setting('f.owner')::uuid,10);
update atum.matrix_invocations set published_event='$e3-published' where fence=(select (r->>'fence')::uuid from e3);
select is(atum_private.cloud_requeue_credit((select (r->>'reservation')::uuid from e3)),'{"creditedMicroProtons":0,"creditedComputeSeconds":0}'::jsonb,'a turn whose answer was published gets no credit');
select is(pg_temp.credit_ops((select (r->>'reservation')::uuid from e3)),0::bigint,'and no ledger operation is recorded for it');
select isnt(pg_temp.money(),current_setting('t.e3_money'),'its money stays spent');
-- (put away: the test turn is finished by hand so the agent is free again)
update atum.matrix_invocations set state='completed',transaction_id=gen_random_uuid() where fence=(select (r->>'fence')::uuid from e3);
update atum_private.cloud_agent_queue set state='done',terminal_reason='answered' where agent_principal=current_setting('f.agent')::uuid and seq=(select (r->>'seq')::bigint from e3);

-- D. Only the fence's own settlement is credited: a release, a measured settlement and a delivered answer are what they are.
select set_config('t.e4_money',pg_temp.money(),true);
create temporary table e4 on commit drop as select pg_temp.turn('$e4') r;
select pg_temp.call((select (r->>'reservation')::uuid from e4),'m-e4a',300,120);
select atum.cloud_admission_settle((select (r->>'reservation')::uuid from e4),'closed-elsewhere','[{"requestKey":"m-e4a","chargedMicroProtons":120}]'::jsonb,5);
select is(atum_private.cloud_requeue_credit((select (r->>'reservation')::uuid from e4)),'{"creditedMicroProtons":0,"creditedComputeSeconds":0}'::jsonb,'a measured settlement is not credited');
select is((pg_temp.requeue((select (r->>'seq')::bigint from e4),(select r->>'fence' from e4))->>'attempt'),'1','a turn closed by something else is put back as before');
select is(pg_temp.credit_ops((select (r->>'reservation')::uuid from e4)),0::bigint,'with nothing credited');
select ok(pg_temp.rerun('$e4','18200000-0000-4000-8000-0000000000d4',90) ~ '^settled:90:3:answered:complete:','and answered');

-- F. A scheduled occurrence's spent run, closed by the fence, is given back too.
select set_config('t.f_avail',pg_temp.avail()::text,true);
select set_config('t.f_used',pg_temp.used()::text,true);
create temporary table f1 on commit drop as select pg_temp.occ_turn('o-expired') r;
select pg_temp.call((select (r->>'reservation')::uuid from f1),'m-f1a',300,120);
select pg_temp.call((select (r->>'reservation')::uuid from f1),'m-f1b',200);
select pg_temp.past((select (r->>'reservation')::uuid from f1));
select atum_private.cloud_admission_expire_owner(current_setting('f.owner')::uuid,10);
select is(pg_temp.money(),(current_setting('t.f_avail')::bigint-320)||'/'||(current_setting('t.f_used')::integer+60),'the fence charged the occurrence''s spent run');
select is((pg_temp.requeue((select (r->>'seq')::bigint from f1),(select r->>'id' from f1),'none','[]',true)->>'attempt'),'1','the occurrence is put back');
select is(pg_temp.money(),current_setting('t.f_avail')||'/'||current_setting('t.f_used'),'and everything the fence took is given back');
select is((select credited_micro_protons||':'||credited_compute_seconds from atum_private.cloud_requeues where spent_id=(select (r->>'id')::uuid from f1)),(320+pg_temp.cost(60))||':60','as the log says');
select pg_temp.take();
create temporary table f1d on commit drop as select pg_temp.occ('dispatch',jsonb_build_object('occurrenceId',(select r->>'id' from f1))) r;
select pg_temp.agent(jsonb_build_object('operation','dispatched','seq',(select r->'seq' from f1),'leaseToken',pg_temp.term(),'invocationId',(select r->>'id' from f1)));
select pg_temp.call((select (r->'budget'->>'reservationId')::uuid from f1d),'m-f1c',300,90);
select pg_temp.commit((select (r->>'seq')::bigint from f1),(select r->>'id' from f1),pg_temp.home(),'18200000-0000-4000-8000-0000000000d7',null,null,true);
select is(pg_temp.money(),(current_setting('t.f_avail')::bigint-90)||'/'||(current_setting('t.f_used')::integer+3),'its new run is answered for the price of one answer');

-- E. The other funding modes, on the credit itself: a wallet with compute credits, a wallet whose seconds an operator already returned, and
--    paid access (no seconds pool). Each owner has one agent and a funded wallet; the reservation is closed by the fence, then credited.
create function pg_temp.funded(p_name text,p_credits integer) returns jsonb language plpgsql as $$
declare v_owner uuid; v_agent uuid;
begin
  v_owner:=(atum.matrix_resolve_principal('https://funding.test/',p_name)->>'principal')::uuid;
  v_agent:=atum.matrix_assign_agent(v_owner,'https://funding.test/',p_name||'-x','@'||p_name||'-x:funding.test');
  insert into atum.cloud_paid_access(owner,paid_through) values(v_owner,clock_timestamp()+interval '30 days');
  perform ledger.grant_promo(v_owner,2000000000,'test-wallet','test-wallet:'||p_name);
  if p_credits is not null then insert into atum.cloud_wallet_compute_credits(owner,available_seconds) values(v_owner,p_credits); end if;
  perform atum.cloud_wallet_funding_set(v_owner,gen_random_uuid(),true);
  return jsonb_build_object('owner',v_owner,'agent',v_agent);
end $$;
create function pg_temp.w_reserve(p_who jsonb,p_key text) returns uuid language sql as $$
  select (atum.cloud_admission_reserve((p_who->>'owner')::uuid,(p_who->>'agent')::uuid,jsonb_build_object('kind','turn','roomId','!w:test','eventId','$'||p_key),
    'turn:'||p_key,600,300)->>'reservationId')::uuid $$;
create function pg_temp.w_state(p_who jsonb) returns text language sql as $$
  select (ledger._balances((p_who->>'owner')::uuid)->>'available')||'/'||(ledger._balances((p_who->>'owner')::uuid)->>'held')||'/'
    ||coalesce((select held_seconds||':'||used_seconds from atum.cloud_wallet_compute_credits where owner=(p_who->>'owner')::uuid),'none') $$;
-- E1. A wallet with compute credits.
select set_config('t.wa',pg_temp.funded('wcredits',3600)::text,true);
create temporary table wa on commit drop as select pg_temp.w_reserve(current_setting('t.wa')::jsonb,'wa') id;
select is((select compute_funding||':'||funding from atum.cloud_admission_reservations where id=(select id from wa)),'wallet:wallet','the turn is funded by the wallet and its compute credits');
select is(pg_temp.w_state(current_setting('t.wa')::jsonb),(2000000000-600-pg_temp.cost(300))||'/'||(600+pg_temp.cost(300))||'/0:0','the ceiling and 300 seconds are held');
select pg_temp.call((select id from wa),'m-wa-a',300,150);
select pg_temp.call((select id from wa),'m-wa-b',200);
select pg_temp.past((select id from wa));
select atum_private.cloud_admission_expire_owner((current_setting('t.wa')::jsonb->>'owner')::uuid,10);
select is(pg_temp.w_state(current_setting('t.wa')::jsonb),(2000000000-350-pg_temp.cost(300))||'/0/0:0','the fence charged 350 and consumed the 300 seconds');
select is(atum_private.cloud_requeue_credit((select id from wa)),jsonb_build_object('creditedMicroProtons',350+pg_temp.cost(300),'creditedComputeSeconds',300),'the credit gives back the Protons and the seconds');
select is(pg_temp.w_state(current_setting('t.wa')::jsonb),'2000000000/0/0:0','the wallet and the credits are whole');
select is(atum_private.cloud_requeue_credit((select id from wa)),jsonb_build_object('creditedMicroProtons',350+pg_temp.cost(300),'creditedComputeSeconds',300),'again, it answers with the credit recorded');
select is(pg_temp.w_state(current_setting('t.wa')::jsonb),'2000000000/0/0:0','and moves nothing');
select is(pg_temp.broken(),0::bigint,'every ledger invariant holds');
-- E2. An operator already reversed the charge: only the seconds are left to give back.
select set_config('t.wb',pg_temp.funded('wreversed',3600)::text,true);
create temporary table wb on commit drop as select pg_temp.w_reserve(current_setting('t.wb')::jsonb,'wb') id;
select pg_temp.call((select id from wb),'m-w2a',300,100);
select pg_temp.past((select id from wb));
select atum_private.cloud_admission_expire_owner((current_setting('t.wb')::jsonb->>'owner')::uuid,10);
select ledger.reverse((select id from ledger.operations where kind='settle_usage' and idempotency_key='cloud-settle:'||(select id from wb)::text||':expiry:'||(select id from wb)::text),
  'operator refund','test','op-wb');
select is(pg_temp.w_state(current_setting('t.wb')::jsonb),'2000000000/0/0:0','the operator has returned the Protons');
select is(atum_private.cloud_requeue_credit((select id from wb)),'{"creditedMicroProtons":0,"creditedComputeSeconds":300}'::jsonb,'the credit gives back the seconds only (never the Protons twice)');
select is(pg_temp.w_state(current_setting('t.wb')::jsonb),'2000000000/0/0:0','the wallet is whole, not richer');
-- E3. Paid access: no seconds pool, so only the Protons move.
select set_config('t.wc',pg_temp.funded('wpaid',null)::text,true);
create temporary table wc on commit drop as select pg_temp.w_reserve(current_setting('t.wc')::jsonb,'wc') id;
select is((select compute_funding from atum.cloud_admission_reservations where id=(select id from wc)),'wallet','the paid row still uses wallet compute');
select pg_temp.call((select id from wc),'m-w3a',300,150);
select pg_temp.call((select id from wc),'m-w3b',100);
select pg_temp.past((select id from wc));
select atum_private.cloud_admission_expire_owner((current_setting('t.wc')::jsonb->>'owner')::uuid,10);
select is(pg_temp.w_state(current_setting('t.wc')::jsonb),(2000000000-250-pg_temp.cost(300))||'/0/none','the fence charged 250');
-- (a credits row that appears while the paid-access turn runs is not that turn's to settle, nor to give back)
insert into atum.cloud_wallet_compute_credits(owner,available_seconds) values((current_setting('t.wc')::jsonb->>'owner')::uuid,1000);
select is(atum_private.cloud_requeue_credit((select id from wc)),jsonb_build_object('creditedMicroProtons',250+pg_temp.cost(300),'creditedComputeSeconds',300),'the credit gives the Protons back');
select is(pg_temp.w_state(current_setting('t.wc')::jsonb),'2000000000/0/0:0','and leaves a credits row that appeared meanwhile alone');
select is(pg_temp.broken(),0::bigint,'every ledger invariant holds');

-- ══ Verifier fix 3: an undelivered turn is free whenever its end arrives ═════════════════════════
-- 0238 releases a turn that ends `failed` or `uncertain` (a completion, or the abandon of a dispatched item, which always reports
-- `uncertain`), but its settlement took the expiry branch before it looked at the outcome. An end that arrived after the reservation's
-- deadline met the expiry fence (every unbilled call at its ceiling, the whole compute hold) and was charged; one that arrived after a
-- sweeper had closed the reservation conflicted on the fence's key and stayed charged. Each case below is called as production calls it
-- (the Shell's service_role: the invocations route's `complete`, the agent route's `abandon`; `\gset` captures the result and the
-- assertions run after `reset role`). The funding modes the fixture's agent does not have (wallet compute credits, paid access) call the
-- settlement itself, as the superuser harness. `answered` and `stopped` ends and a published answer are charged, as before.
create function pg_temp.end_inv(p_event text,p_fence text,p_outcome text,p_lease text,p_compute integer default 0) returns jsonb language sql as $$
  select atum.cloud_controller_operation('16100000-0000-4000-8000-000000000001',repeat('c',64),'invocations',current_setting('f.executor')::uuid,
    jsonb_build_object('operation','complete','executorId',current_setting('f.executor'),'roomId','!rq:test','eventId',p_event,'requestHash',repeat('5',64),
      'senderDevice','PHONE4TQ2N','protocol',3,'admission','automatic','leaseToken',p_lease,'invocationId',p_fence,'outcome',p_outcome,
      'usage',jsonb_build_object('computeSeconds',p_compute))) $$;
create function pg_temp.abandon_svc(p_seq bigint,p_lease text,p_gen bigint,p_outbox uuid) returns jsonb language sql as $$
  select atum.cloud_controller_agent('16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
    jsonb_build_object('executorId',current_setting('f.executor'),'operation','abandon','seq',p_seq,'leaseToken',p_lease,'leaseGeneration',p_gen,'reason','failed',
      'outbox',pg_temp.outbox(p_outbox,'status','couldnt_confirm'))) $$;
create function pg_temp.finish(p_seq bigint) returns void language sql as $$
  update atum_private.cloud_agent_queue set state='done',terminal_reason='failed' where agent_principal=current_setting('f.agent')::uuid and seq=p_seq $$;
create function pg_temp.receipts(p_res uuid) returns jsonb language sql as $$
  select coalesce(jsonb_agg(jsonb_build_object('requestKey',request_key,'chargedMicroProtons',charged_micro_protons) order by request_key),'[]'::jsonb)
  from atum.cloud_admission_model_calls where reservation=p_res $$;
-- The settlement as the completion calls it (error text, or 'no error').
create function pg_temp.settle(p_res uuid,p_key text,p_outcome text,p_compute integer default 0) returns text language sql as $$
  select pg_temp.err(format('select atum_private.cloud_admission_settle_outcome(%L,%L,%L,%s,%L)',p_res,p_key,pg_temp.receipts(p_res),p_compute,p_outcome)) $$;
create function pg_temp.outcome(p_fence text) returns text language sql as $$
  select coalesce((select outcome from atum_private.cloud_invocation_outcomes where invocation=p_fence::uuid),'-') $$;
select set_config('t.g_term',pg_temp.term()::text,true), set_config('t.g_gen',pg_temp.gen()::text,true);

-- G1. The completion arrives after the deadline and nobody has swept: `failed`, then the controller's repeat of it.
select set_config('t.g1_money',pg_temp.money(),true);
create temporary table g1 on commit drop as select pg_temp.turn('$g1') r;
select set_config('t.g1_fence',(select r->>'fence' from g1),true), set_config('t.g1_res',(select r->>'reservation' from g1),true), set_config('t.g1_seq',(select r->>'seq' from g1),true);
select pg_temp.call(current_setting('t.g1_res')::uuid,'m-g1a',300,120);
select pg_temp.call(current_setting('t.g1_res')::uuid,'m-g1b',200);
select pg_temp.past(current_setting('t.g1_res')::uuid);
select is(pg_temp.settled(current_setting('t.g1_res')::uuid),'open:-:-:-:-','G1: the reservation is past its deadline and still open');
set local role service_role;
select pg_temp.err(format('select pg_temp.end_inv(%L,%L,%L,%L)','$g1',current_setting('t.g1_fence'),'failed',current_setting('t.g_term'))) as g1_end \gset
select pg_temp.err(format('select pg_temp.end_inv(%L,%L,%L,%L)','$g1',current_setting('t.g1_fence'),'failed',current_setting('t.g_term'))) as g1_repeat \gset
reset role;
select is(:'g1_end'::text,'no error','G1: service_role completes the turn as failed');
select is(pg_temp.money(),current_setting('t.g1_money'),'G1: and the turn that failed after its deadline cost nothing');
select is(pg_temp.settled(current_setting('t.g1_res')::uuid),'settled:320:60:-:expiry:'||current_setting('t.g1_res'),'G1: (the fence closed it, as before; the credit is the ledger''s)');
select is(pg_temp.credit_ops(current_setting('t.g1_res')::uuid),1::bigint,'G1: the credit is one ledger operation');
select is(pg_temp.outcome(current_setting('t.g1_fence'))||':'||(pg_temp.ledger('$g1')).state,'failed:completed','G1: the failure is the recorded outcome and the invocation is completed');
select is(:'g1_repeat'::text,'no error','G1: the controller''s repeat of the completion is answered');
select is(pg_temp.money()||'/'||pg_temp.credit_ops(current_setting('t.g1_res')::uuid),current_setting('t.g1_money')||'/1','G1: and moves nothing more');
select is(pg_temp.broken(),0::bigint,'G1: every ledger invariant holds');
select pg_temp.finish(current_setting('t.g1_seq')::bigint);

-- G2. A sweeper closed it first; the completion says `uncertain` (0238's watchdog and the abandon of a dispatched item say this too).
select set_config('t.g2_money',pg_temp.money(),true);
create temporary table g2 on commit drop as select pg_temp.turn('$g2') r;
select set_config('t.g2_fence',(select r->>'fence' from g2),true), set_config('t.g2_res',(select r->>'reservation' from g2),true), set_config('t.g2_seq',(select r->>'seq' from g2),true);
select pg_temp.call(current_setting('t.g2_res')::uuid,'m-g2a',300,120);
select pg_temp.call(current_setting('t.g2_res')::uuid,'m-g2b',200);
select pg_temp.past(current_setting('t.g2_res')::uuid);
select is(atum_private.cloud_admission_expire_owner(current_setting('f.owner')::uuid,10),1,'G2: a sweeper closes the reservation after its deadline');
select is(pg_temp.settled(current_setting('t.g2_res')::uuid),'settled:320:60:-:expiry:'||current_setting('t.g2_res'),'G2: the fence charged the billed call, the unbilled one at its ceiling and the whole compute hold');
select isnt(pg_temp.money(),current_setting('t.g2_money'),'G2: so the owner is out of pocket until the turn''s end arrives');
set local role service_role;
select pg_temp.err(format('select pg_temp.end_inv(%L,%L,%L,%L)','$g2',current_setting('t.g2_fence'),'uncertain',current_setting('t.g_term'))) as g2_end \gset
select pg_temp.err(format('select pg_temp.end_inv(%L,%L,%L,%L)','$g2',current_setting('t.g2_fence'),'uncertain',current_setting('t.g_term'))) as g2_repeat \gset
reset role;
select is(:'g2_end'::text,'no error','G2: service_role completes the turn as uncertain (it conflicted on the fence''s key before)');
select is(pg_temp.money(),current_setting('t.g2_money'),'G2: and everything the fence took is back');
select is(pg_temp.settled(current_setting('t.g2_res')::uuid),'settled:320:60:-:expiry:'||current_setting('t.g2_res'),'G2: the reservation keeps what the fence settled');
select is(pg_temp.credit_ops(current_setting('t.g2_res')::uuid),1::bigint,'G2: one ledger operation');
select is(pg_temp.outcome(current_setting('t.g2_fence'))||':'||(pg_temp.ledger('$g2')).state,'uncertain:completed','G2: the outcome is recorded and the invocation completed');
select is(:'g2_repeat'::text,'no error','G2: a repeat is answered');
select is(pg_temp.money()||'/'||pg_temp.credit_ops(current_setting('t.g2_res')::uuid),current_setting('t.g2_money')||'/1','G2: and moves nothing');
select is(pg_temp.broken(),0::bigint,'G2: every ledger invariant holds');
select pg_temp.finish(current_setting('t.g2_seq')::bigint);

-- G3. The abandon of a dispatched item (the new term clears what the old one left) after a sweep.
select set_config('t.g3_money',pg_temp.money(),true);
create temporary table g3 on commit drop as select pg_temp.turn('$g3') r;
select set_config('t.g3_res',(select r->>'reservation' from g3),true), set_config('t.g3_seq',(select r->>'seq' from g3),true);
select pg_temp.call(current_setting('t.g3_res')::uuid,'m-g3a',300,120);
select pg_temp.call(current_setting('t.g3_res')::uuid,'m-g3b',200);
select pg_temp.past(current_setting('t.g3_res')::uuid);
select atum_private.cloud_admission_expire_owner(current_setting('f.owner')::uuid,10);
select isnt(pg_temp.money(),current_setting('t.g3_money'),'G3: the sweeper has charged the turn');
set local role service_role;
select pg_temp.abandon_svc(current_setting('t.g3_seq')::bigint,current_setting('t.g_term'),current_setting('t.g_gen')::bigint,'18200000-0000-4000-8000-0000000000e1') as g3_abandon \gset
reset role;
select is((:'g3_abandon'::jsonb)->>'state'||':'||((:'g3_abandon'::jsonb)->>'outcome'),'done:uncertain','G3: service_role abandons the dispatched item (it failed on the conflict before, and the item stayed stuck)');
select is(pg_temp.money(),current_setting('t.g3_money'),'G3: and the turn costs nothing');
select is(pg_temp.credit_ops(current_setting('t.g3_res')::uuid),1::bigint,'G3: one ledger operation');
select is((pg_temp.queue(current_setting('t.g3_seq')::bigint)).state,'done','G3: the queue item is done');
select is(pg_temp.broken(),0::bigint,'G3: every ledger invariant holds');

-- G4. The same abandon when the deadline passed but nobody has swept.
select set_config('t.g4_money',pg_temp.money(),true);
create temporary table g4 on commit drop as select pg_temp.turn('$g4') r;
select set_config('t.g4_res',(select r->>'reservation' from g4),true), set_config('t.g4_seq',(select r->>'seq' from g4),true);
select pg_temp.call(current_setting('t.g4_res')::uuid,'m-g4a',300,120);
select pg_temp.call(current_setting('t.g4_res')::uuid,'m-g4b',200);
select pg_temp.past(current_setting('t.g4_res')::uuid);
set local role service_role;
select pg_temp.abandon_svc(current_setting('t.g4_seq')::bigint,current_setting('t.g_term'),current_setting('t.g_gen')::bigint,'18200000-0000-4000-8000-0000000000e2') as g4_abandon \gset
reset role;
select is((:'g4_abandon'::jsonb)->>'state'||':'||((:'g4_abandon'::jsonb)->>'outcome'),'done:uncertain','G4: service_role abandons a dispatched item whose reservation is open and past its deadline');
select is(pg_temp.money(),current_setting('t.g4_money'),'G4: and the turn costs nothing');
select is(pg_temp.settled(current_setting('t.g4_res')::uuid),'settled:320:60:-:expiry:'||current_setting('t.g4_res'),'G4: (the fence closed it, as before)');
select is(pg_temp.credit_ops(current_setting('t.g4_res')::uuid),1::bigint,'G4: one ledger operation');
select is(pg_temp.broken(),0::bigint,'G4: every ledger invariant holds');

-- G5. An `answered` or `stopped` end is charged, as before: the fence's conservative close stands, nothing is credited.
select set_config('t.g5_money',pg_temp.money(),true);
create temporary table g5 on commit drop as select pg_temp.turn('$g5') r;
select set_config('t.g5_fence',(select r->>'fence' from g5),true), set_config('t.g5_res',(select r->>'reservation' from g5),true), set_config('t.g5_seq',(select r->>'seq' from g5),true);
select pg_temp.call(current_setting('t.g5_res')::uuid,'m-g5a',100);
select pg_temp.past(current_setting('t.g5_res')::uuid);
set local role service_role;
select pg_temp.err(format('select pg_temp.end_inv(%L,%L,%L,%L,3)','$g5',current_setting('t.g5_fence'),'answered',current_setting('t.g_term'))) as g5_end \gset
reset role;
select is(:'g5_end'::text,'no error','G5: an answered end after the deadline is accepted');
select is(pg_temp.settled(current_setting('t.g5_res')::uuid),'settled:100:60:-:expiry:'||current_setting('t.g5_res'),'G5: and charged what the fence charged (the unbilled call at its ceiling, the whole compute hold)');
select is(pg_temp.credit_ops(current_setting('t.g5_res')::uuid),0::bigint,'G5: with no credit');
select isnt(pg_temp.money(),current_setting('t.g5_money'),'G5: the owner paid for an answer');
select pg_temp.finish(current_setting('t.g5_seq')::bigint);
select set_config('t.g5b_money',pg_temp.money(),true);
create temporary table g5b on commit drop as select pg_temp.turn('$g5b') r;
select set_config('t.g5b_fence',(select r->>'fence' from g5b),true), set_config('t.g5b_res',(select r->>'reservation' from g5b),true), set_config('t.g5b_seq',(select r->>'seq' from g5b),true);
select pg_temp.call(current_setting('t.g5b_res')::uuid,'m-g5b',100);
select pg_temp.past(current_setting('t.g5b_res')::uuid);
select atum_private.cloud_admission_expire_owner(current_setting('f.owner')::uuid,10);
select set_config('t.g5b_swept',pg_temp.money(),true);
set local role service_role;
select pg_temp.err(format('select pg_temp.end_inv(%L,%L,%L,%L)','$g5b',current_setting('t.g5b_fence'),'stopped',current_setting('t.g_term'))) as g5b_end \gset
reset role;
select is(:'g5b_end'::text,'P0001:cloud_request_conflict','G5: a stopped end after a sweep still conflicts on the fence''s key (unchanged)');
select is(pg_temp.money()||'/'||pg_temp.credit_ops(current_setting('t.g5b_res')::uuid),current_setting('t.g5b_swept')||'/0','G5: a stopped end after a sweep credits nothing (the money the fence took stays taken)');
select is(pg_temp.broken(),0::bigint,'G5: every ledger invariant holds');
update atum.matrix_invocations set state='completed',transaction_id=coalesce(transaction_id,gen_random_uuid()) where fence=current_setting('t.g5b_fence')::uuid;
select pg_temp.finish(current_setting('t.g5b_seq')::bigint);

-- G6. An answer that reached the room is never credited (0238's test, whichever way the deadline went).
select set_config('t.g6_money',pg_temp.money(),true);
create temporary table g6 on commit drop as select pg_temp.turn('$g6') r;
select set_config('t.g6_fence',(select r->>'fence' from g6),true), set_config('t.g6_res',(select r->>'reservation' from g6),true), set_config('t.g6_seq',(select r->>'seq' from g6),true);
select pg_temp.call(current_setting('t.g6_res')::uuid,'m-g6a',100);
select pg_temp.past(current_setting('t.g6_res')::uuid);
select atum_private.cloud_admission_expire_owner(current_setting('f.owner')::uuid,10);
update atum.matrix_invocations set published_event='$g6-published' where fence=current_setting('t.g6_fence')::uuid;
select set_config('t.g6_swept',pg_temp.money(),true);
set local role service_role;
select pg_temp.err(format('select pg_temp.end_inv(%L,%L,%L,%L)','$g6',current_setting('t.g6_fence'),'failed',current_setting('t.g_term'))) as g6_end \gset
reset role;
select is(:'g6_end'::text,'no error','G6: the completion itself is accepted');
select is(pg_temp.money()||'/'||pg_temp.credit_ops(current_setting('t.g6_res')::uuid),current_setting('t.g6_swept')||'/0','G6: a failed end after a sweep, for a turn whose answer was published, is not credited');
select pg_temp.finish(current_setting('t.g6_seq')::bigint);
create temporary table g6b on commit drop as select pg_temp.turn('$g6b') r;
select set_config('t.g6b_fence',(select r->>'fence' from g6b),true), set_config('t.g6b_res',(select r->>'reservation' from g6b),true), set_config('t.g6b_seq',(select r->>'seq' from g6b),true);
select pg_temp.call(current_setting('t.g6b_res')::uuid,'m-g6b',100);
select pg_temp.past(current_setting('t.g6b_res')::uuid);
update atum.matrix_invocations set published_event='$g6b-published' where fence=current_setting('t.g6b_fence')::uuid;
select set_config('t.g6b_before',pg_temp.money(),true);
set local role service_role;
select pg_temp.err(format('select pg_temp.end_inv(%L,%L,%L,%L)','$g6b',current_setting('t.g6b_fence'),'uncertain',current_setting('t.g_term'))) as g6b_end \gset
reset role;
select is(:'g6b_end'::text,'no error','G6: the completion is accepted');
select is(pg_temp.settled(current_setting('t.g6b_res')::uuid)||'/'||pg_temp.credit_ops(current_setting('t.g6b_res')::uuid),'settled:100:60:-:expiry:'||current_setting('t.g6b_res')||'/0',
  'G6: the same end, past the deadline and not swept, charges what the fence charged and credits nothing');
select isnt(pg_temp.money(),current_setting('t.g6b_before'),'G6: the unbilled call and the compute hold are paid for');
select pg_temp.finish(current_setting('t.g6b_seq')::bigint);
select is(pg_temp.broken(),0::bigint,'G6: every ledger invariant holds');

-- G7. A scheduled occurrence's spent run: the abandon of a dispatched occurrence after a sweep.
select set_config('t.g7_money',pg_temp.money(),true);
create temporary table g7 on commit drop as select pg_temp.occ_turn('o-abandon-swept') r;
select set_config('t.g7_res',(select r->>'reservation' from g7),true), set_config('t.g7_seq',(select r->>'seq' from g7),true), set_config('t.g7_id',(select r->>'id' from g7),true);
select pg_temp.call(current_setting('t.g7_res')::uuid,'m-g7a',300,120);
select pg_temp.call(current_setting('t.g7_res')::uuid,'m-g7b',200);
select pg_temp.past(current_setting('t.g7_res')::uuid);
select atum_private.cloud_admission_expire_owner(current_setting('f.owner')::uuid,10);
set local role service_role;
select pg_temp.abandon_svc(current_setting('t.g7_seq')::bigint,current_setting('t.g_term'),current_setting('t.g_gen')::bigint,'18200000-0000-4000-8000-0000000000e4') as g7_abandon \gset
reset role;
select is((:'g7_abandon'::jsonb)->>'state'||':'||((:'g7_abandon'::jsonb)->>'outcome'),'done:uncertain','G7: service_role abandons a dispatched occurrence');
select is(pg_temp.money(),current_setting('t.g7_money'),'G7: and its spent run costs nothing');
select is((pg_temp.occurrence(current_setting('t.g7_id'))).state||':'||(pg_temp.occurrence(current_setting('t.g7_id'))).outcome,'completed:uncertain','G7: the occurrence is completed as uncertain');
select is(pg_temp.broken(),0::bigint,'G7: every ledger invariant holds');

-- G8. The watchdog's release of a stalled turn that made no model call, when its reservation is past the deadline: the compute hold
--     the fence consumed (no call, so no Protons) is given back.
select set_config('t.g8_money',pg_temp.money(),true);
create temporary table g8 on commit drop as select pg_temp.turn('$g8') r;
select set_config('t.g8_fence',(select r->>'fence' from g8),true), set_config('t.g8_res',(select r->>'reservation' from g8),true), set_config('t.g8_seq',(select r->>'seq' from g8),true);
select pg_temp.past(current_setting('t.g8_res')::uuid);
select is(atum_private.cloud_watchdog_release_turn(current_setting('t.g8_res')::uuid,current_setting('t.g8_fence')::uuid),true,'G8: the watchdog ends the stalled turn');
select is(pg_temp.money(),current_setting('t.g8_money'),'G8: and its compute hold is not charged');
select is(pg_temp.settled(current_setting('t.g8_res')::uuid),'settled:0:60:-:expiry:'||current_setting('t.g8_res'),'G8: (the fence closed it, as before)');
select pg_temp.finish(current_setting('t.g8_seq')::bigint);

-- G9. The funding modes the fixture's agent does not have, by the settlement itself: a wallet with compute credits (open past the
--     deadline, then swept), and paid access. Every one ends `uncertain`/`failed` and is whole again; `answered` is charged.
select set_config('t.fw1',pg_temp.funded('wsettle1',3600)::text,true);
create temporary table fw1 on commit drop as select pg_temp.w_reserve(current_setting('t.fw1')::jsonb,'ws1') id;
select pg_temp.call((select id from fw1),'m-ws1a',300,150);
select pg_temp.call((select id from fw1),'m-ws1b',200);
select pg_temp.past((select id from fw1));
select is(pg_temp.settle((select id from fw1),'complete:ws1','uncertain'),'no error','G9: a wallet turn (compute credits) ends uncertain after its deadline');
select is(pg_temp.w_state(current_setting('t.fw1')::jsonb),'2000000000/0/0:0','G9: the wallet and the credits are whole');
select is(pg_temp.settle((select id from fw1),'complete:ws1','uncertain'),'no error','G9: a repeat is answered');
select is(pg_temp.w_state(current_setting('t.fw1')::jsonb)||'/'||pg_temp.credit_ops((select id from fw1)),'2000000000/0/0:0/1','G9: and moves nothing');
select set_config('t.fw2',pg_temp.funded('wsettle2',3600)::text,true);
create temporary table fw2 on commit drop as select pg_temp.w_reserve(current_setting('t.fw2')::jsonb,'ws2') id;
select pg_temp.call((select id from fw2),'m-ws2a',300,150);
select pg_temp.past((select id from fw2));
select atum_private.cloud_admission_expire_owner((current_setting('t.fw2')::jsonb->>'owner')::uuid,10);
select is(pg_temp.w_state(current_setting('t.fw2')::jsonb),(2000000000-150-pg_temp.cost(300))||'/0/0:0','G9: a sweeper closes a second wallet turn (150 and the 300 seconds)');
select is(pg_temp.settle((select id from fw2),'complete:ws2','failed'),'no error','G9: its failed end arrives afterwards');
select is(pg_temp.w_state(current_setting('t.fw2')::jsonb),'2000000000/0/0:0','G9: and the sweeper''s charge is given back');
select set_config('t.fw3',pg_temp.funded('wsettle3',null)::text,true);
create temporary table fw3 on commit drop as select pg_temp.w_reserve(current_setting('t.fw3')::jsonb,'ws3') id;
select pg_temp.call((select id from fw3),'m-ws3a',300,150);
select pg_temp.call((select id from fw3),'m-ws3b',100);
select pg_temp.past((select id from fw3));
select is(pg_temp.settle((select id from fw3),'complete:ws3','uncertain'),'no error','G9: a paid-access turn ends uncertain after its deadline');
select is(pg_temp.w_state(current_setting('t.fw3')::jsonb),'2000000000/0/none','G9: the Protons are back (paid access has no seconds pool)');
select is(pg_temp.settle((select id from fw3),'complete:ws3','uncertain'),'no error','G9: a repeat is answered');
select is(pg_temp.w_state(current_setting('t.fw3')::jsonb)||'/'||pg_temp.credit_ops((select id from fw3)),'2000000000/0/none/1','G9: and moves nothing');
select set_config('t.fw4',pg_temp.funded('wsettle4',3600)::text,true);
create temporary table fw4 on commit drop as select pg_temp.w_reserve(current_setting('t.fw4')::jsonb,'ws4') id;
select pg_temp.call((select id from fw4),'m-ws4a',300,150);
select pg_temp.past((select id from fw4));
select pg_temp.settle((select id from fw4),'complete:ws4','answered',3);
select is(pg_temp.w_state(current_setting('t.fw4')::jsonb)||'/'||pg_temp.credit_ops((select id from fw4)),(2000000000-150-pg_temp.cost(300))||'/0/0:0/0','G9: an answered wallet turn after its deadline stays charged');
select is(pg_temp.broken(),0::bigint,'G9: every ledger invariant holds');

-- G10. A release stays what it was: 0238's own settlement of an undelivered end inside the deadline is not the fence's, and a repeat that
--      names another outcome or another key still conflicts.
select set_config('t.fw5',pg_temp.funded('wsettle5',3600)::text,true);
create temporary table fw5 on commit drop as select pg_temp.w_reserve(current_setting('t.fw5')::jsonb,'ws5') id;
select pg_temp.call((select id from fw5),'m-ws5a',300,150);
select is(pg_temp.settle((select id from fw5),'complete:ws5','failed'),'no error','G10: a wallet turn ends failed inside its deadline');
select is(pg_temp.w_state(current_setting('t.fw5')::jsonb)||'/'||pg_temp.credit_ops((select id from fw5)),'2000000000/0/0:0/0','G10: it is released, with nothing to credit');
select is(pg_temp.settle((select id from fw5),'complete:ws5','failed'),'no error','G10: the same end again is answered');
select is(pg_temp.settle((select id from fw5),'complete:ws5','uncertain'),'P0001:cloud_request_conflict','G10: another outcome is a conflict');
select is(pg_temp.settle((select id from fw5),'complete:elsewhere','failed'),'P0001:cloud_request_conflict','G10: and so is another key');
select is(pg_temp.w_state(current_setting('t.fw5')::jsonb)||'/'||pg_temp.credit_ops((select id from fw5)),'2000000000/0/0:0/0','G10: and nothing moved');

-- G11. Nothing about who may call the settlement changed.
select is((select count(*) from pg_proc p where p.oid='atum_private.cloud_admission_settle_outcome(uuid,text,jsonb,integer,text)'::regprocedure and p.prosecdef
    and exists(select 1 from unnest(coalesce(p.proconfig,'{}')) c where c like 'search_path=pg_catalog%pg_temp')
    and not has_function_privilege('service_role',p.oid,'EXECUTE') and not has_function_privilege('anon',p.oid,'EXECUTE')
    and not has_function_privilege('authenticated',p.oid,'EXECUTE') and not has_function_privilege('ledger_service',p.oid,'EXECUTE')),1::bigint,
  'G11: the settlement is security definer with a pinned search path and nobody may call it directly');

-- G12. The runbook's monitor (an undelivered turn must never stay charged by the fence) finds nothing after the cases above, and finds a
--      turn the fence charged whose undelivered end was recorded without the credit (a control row, removed again).
create function pg_temp.monitor() returns bigint language sql as $$
  select count(*) from (
    select r.id, r.settled_at, o.outcome
      from atum.cloud_admission_reservations r
      join atum_private.cloud_model_grants g on g.reservation = r.id
      join atum_private.cloud_invocation_outcomes o on o.invocation = g.invocation
     where r.state = 'settled' and r.settlement_key = 'expiry:' || r.id::text
       and o.outcome in ('failed', 'uncertain')
       and not atum_private.cloud_answer_published(r.id)
       and not exists (select 1 from ledger.operations x where x.kind = 'cloud_admission_settle' and x.idempotency_key = 'cloud-credit:' || r.id::text)) q $$;
select is(pg_temp.monitor(),0::bigint,'G12: no turn the fence charged ended undelivered without its credit');
insert into atum_private.cloud_invocation_outcomes(invocation,outcome,compute_seconds) values(current_setting('t.g5b_fence')::uuid,'failed',0);
select is(pg_temp.monitor(),1::bigint,'G12: the monitor finds one that was not credited (a control row)');
delete from atum_private.cloud_invocation_outcomes where invocation=current_setting('t.g5b_fence')::uuid;

-- ══ The two fixes as the Shell calls them: service_role ═════════════════════════════════════════
-- (Same rules as the section below: the role makes the calls, `\gset` captures the results, the assertions run after `reset role`.)
create function pg_temp.svc_a(p_input jsonb) returns jsonb language sql as $$
  select atum.cloud_controller_agent('16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
    jsonb_build_object('executorId',current_setting('f.executor'))||p_input) $$;
-- 1. A put-back occurrence on its new run; the zombie's `complete` through the occurrences entry point.
create temporary table z3 on commit drop as select pg_temp.occ_turn('o-svc-zombie') r;
select pg_temp.requeue((select (r->>'seq')::bigint from z3),(select r->>'id' from z3),'none','[]',true);
select pg_temp.take();
select pg_temp.occ('dispatch',jsonb_build_object('occurrenceId',(select r->>'id' from z3)));
select pg_temp.agent(jsonb_build_object('operation','dispatched','seq',(select r->'seq' from z3),'leaseToken',pg_temp.term(),'invocationId',(select r->>'id' from z3)));
select set_config('t.z3_id',(select r->>'id' from z3),true);
set local role service_role;
select pg_temp.err(format($q$select atum.cloud_controller_occurrence('16100000-0000-4000-8000-000000000001',repeat('c',64),%L::uuid,%L::jsonb)$q$,
  current_setting('f.executor'),jsonb_build_object('operation','complete','executorId',current_setting('f.executor'),'protocol',3,'occurrenceId',current_setting('t.z3_id'),
    'outcome','failed','usage',jsonb_build_object('computeSeconds',0)))) as svc_zombie \gset
reset role;
select is(:'svc_zombie'::text,'P0001:matrix_denied:wrong_state','service_role cannot complete a put-back occurrence''s new run through the occurrences route');
select is((pg_temp.occurrence((select r->>'id' from z3))).state,'dispatched','which stays dispatched');
select pg_temp.commit((select (r->>'seq')::bigint from z3),(select r->>'id' from z3),pg_temp.home(),'18200000-0000-4000-8000-0000000000d5',null,null,true);
-- 2. A turn the expiry fence charged, put back by service_role: everything is given back.
select set_config('t.sv_money',pg_temp.money(),true);
create temporary table sv1 on commit drop as select pg_temp.turn('$sv1') r;
select pg_temp.call((select (r->>'reservation')::uuid from sv1),'m-sv1a',300,120);
select pg_temp.call((select (r->>'reservation')::uuid from sv1),'m-sv1b',200);
select pg_temp.past((select (r->>'reservation')::uuid from sv1));
select atum_private.cloud_admission_expire_owner(current_setting('f.owner')::uuid,10);
select set_config('t.svc_term',pg_temp.term()::text,true), set_config('t.svc_gen',pg_temp.gen()::text,true),
  set_config('t.sv1_seq',(select r->>'seq' from sv1),true), set_config('t.sv1_fence',(select r->>'fence' from sv1),true);
set local role service_role;
select pg_temp.svc_a(jsonb_build_object('operation','requeue','seq',current_setting('t.sv1_seq')::bigint,'leaseToken',current_setting('t.svc_term'),
  'leaseGeneration',current_setting('t.svc_gen')::bigint,'invocationId',current_setting('t.sv1_fence'),'effect','none','tools','[]'::jsonb)) as svc_credit \gset
reset role;
select is(:'svc_credit'::jsonb,jsonb_build_object('seq',(select r->'seq' from sv1),'state','queued','attempt',1),'service_role puts back a turn whose reservation the fence closed');
select is(pg_temp.money(),current_setting('t.sv_money'),'and the Protons and seconds the fence took are back');
select is((select credited_micro_protons||':'||credited_compute_seconds from atum_private.cloud_requeues where spent_id=current_setting('t.sv1_fence')::uuid),(320+pg_temp.cost(60))||':60','as the log says');
select ok(pg_temp.rerun('$sv1','18200000-0000-4000-8000-0000000000d6',90) ~ '^settled:90:3:answered:complete:','it runs again and is answered');
select is(pg_temp.broken(),0::bigint,'every ledger invariant holds');
select is((select count(*) from pg_proc p where p.oid='atum_private.cloud_requeue_credit(uuid)'::regprocedure and p.prosecdef
    and exists(select 1 from unnest(coalesce(p.proconfig,'{}')) c where c like 'search_path=pg_catalog%pg_temp')
    and not has_function_privilege('service_role',p.oid,'EXECUTE') and not has_function_privilege('anon',p.oid,'EXECUTE')
    and not has_function_privilege('authenticated',p.oid,'EXECUTE') and not has_function_privilege('ledger_service',p.oid,'EXECUTE')),1::bigint,
  'the credit is security definer with a pinned search path and no one may call it directly');

-- ══ Muse review round (2026-10-18) ═════════════════════════════════════════════════════════════
-- M1/M2: the invocations route's `complete` on a put-back message's new run needs the agent's current lease (blocker). M3: a repeat of a
-- requeue is answered with the recorded result only while the item is where that requeue left it. M4: the trial credit has no reversal to
-- honour (a finding that was rejected, pinned here). M5: privileges of the roles that must never reach these entry points.
-- Calls that a process of an earlier term would make go through the Shell's entry point as service_role (`\gset`, assert after `reset role`).
create function pg_temp.recover_inv(p_event text) returns jsonb language sql as $$
  select atum.cloud_controller_operation('16100000-0000-4000-8000-000000000001',repeat('c',64),'invocations',current_setting('f.executor')::uuid,
    jsonb_build_object('operation','recover','executorId',current_setting('f.executor'),'roomId','!rq:test','eventId',p_event,'requestHash',repeat('5',64),'protocol',3)) $$;
-- `complete` with no lease at all (the route lets a caller omit it).
create function pg_temp.end_nolease(p_event text,p_fence text,p_outcome text) returns jsonb language sql as $$
  select atum.cloud_controller_operation('16100000-0000-4000-8000-000000000001',repeat('c',64),'invocations',current_setting('f.executor')::uuid,
    jsonb_build_object('operation','complete','executorId',current_setting('f.executor'),'roomId','!rq:test','eventId',p_event,'requestHash',repeat('5',64),
      'senderDevice','PHONE4TQ2N','protocol',3,'admission','automatic','invocationId',p_fence,'outcome',p_outcome,'usage',jsonb_build_object('computeSeconds',0))) $$;
-- A message dispatched, then put back by the NEXT term and dispatched again by it (so its new run belongs to term 2); returns what the cases need.
create function pg_temp.rerun_open(p_event text) returns jsonb language plpgsql as $$
declare t jsonb; q jsonb; c jsonb; d jsonb;
begin
  t:=pg_temp.turn(p_event);
  perform pg_temp.rotate();
  q:=pg_temp.requeue((t->>'seq')::bigint,t->>'fence','read_only','["read_file"]');
  perform pg_temp.take();
  c:=pg_temp.inv('claim',p_event);
  d:=pg_temp.inv('dispatch',p_event,jsonb_build_object('invocationId',c->>'invocationId'));
  perform pg_temp.agent(jsonb_build_object('operation','dispatched','seq',(t->>'seq')::bigint,'leaseToken',pg_temp.term(),'invocationId',c->>'invocationId'));
  return jsonb_build_object('seq',(t->>'seq')::bigint,'fence1',t->>'fence','fence2',c->>'invocationId','reservation',d->'budget'->>'reservationId','requeue',q);
end $$;

-- M1. The zombie of the earlier term completes the NEW run of a put-back message.
select set_config('t.mz_old',pg_temp.term()::text,true);                     -- the earlier term's lease token (what a zombie of it holds)
select set_config('t.mz_money',pg_temp.money(),true);
create temporary table mz on commit drop as select pg_temp.rerun_open('$mz') r;
select set_config('t.mz_seq',(select r->>'seq' from mz),true), set_config('t.mz_f2',(select r->>'fence2' from mz),true), set_config('t.mz_res',(select r->>'reservation' from mz),true);
select pg_temp.call(current_setting('t.mz_res')::uuid,'m-mz',300,90);
select set_config('t.mz_held',pg_temp.money(),true);
select isnt(current_setting('t.mz_old'),pg_temp.term()::text,'M1: the zombie''s lease token is an earlier term''s: it is not the current one');
set local role service_role;
select pg_temp.recover_inv('$mz') as mz_recover \gset
select pg_temp.err(format('select pg_temp.end_inv(%L,%L,%L,%L)','$mz',current_setting('t.mz_f2'),'failed',current_setting('t.mz_old'))) as mz_old_failed \gset
select pg_temp.err(format('select pg_temp.end_inv(%L,%L,%L,%L)','$mz',current_setting('t.mz_f2'),'answered',current_setting('t.mz_old'))) as mz_old_answered \gset
select pg_temp.err(format('select pg_temp.end_nolease(%L,%L,%L)','$mz',current_setting('t.mz_f2'),'failed')) as mz_none_failed \gset
select pg_temp.err(format('select pg_temp.end_inv(%L,%L,%L,%L)','$mz',current_setting('t.mz_f2'),'failed',gen_random_uuid()::text)) as mz_random_failed \gset
reset role;
select is((:'mz_recover'::jsonb)->>'invocationId',current_setting('t.mz_f2'),'M1: recover hands the new fence to anyone holding the controller''s credential (that is how a zombie learns it)');
select is(:'mz_old_failed'::text,'P0001:matrix_denied:stale_term','M1: a process of the earlier term cannot end the new run as failed');
select is(:'mz_old_answered'::text,'P0001:matrix_denied:stale_term','M1: nor as answered');
select is(:'mz_none_failed'::text,'P0001:matrix_denied:stale_term','M1: a caller that names no lease is refused');
select is(:'mz_random_failed'::text,'P0001:matrix_denied:stale_term','M1: and so is one that names a lease that was never granted');
select is((pg_temp.ledger('$mz')).state||':'||(pg_temp.ledger('$mz')).fence::text,'dispatched:'||current_setting('t.mz_f2'),'M1: the new run is still dispatched');
select is(pg_temp.settled(current_setting('t.mz_res')::uuid),'open:-:-:-:-','M1: its reservation is still open');
select is(pg_temp.money(),current_setting('t.mz_held'),'M1: and its money is still held');
select is((pg_temp.queue(current_setting('t.mz_seq')::bigint)).state||':'||(pg_temp.queue(current_setting('t.mz_seq')::bigint)).dispatched,'taken:true','M1: the queue item is still taken and dispatched, for the term that holds it');
-- The lease the caller names must be live: the current term's own token is refused once its lease has lapsed (the commit would be, at step 5).
select set_config('t.mz_cur',pg_temp.term()::text,true);
select set_config('t.mz_lease_exp',(select expires_at::text from atum_private.matrix_executor_leases where agent=current_setting('f.agent')::uuid),true);
update atum_private.matrix_executor_leases set expires_at=clock_timestamp()-interval '1 second' where agent=current_setting('f.agent')::uuid;
set local role service_role;
select pg_temp.err(format('select pg_temp.end_inv(%L,%L,%L,%L)','$mz',current_setting('t.mz_f2'),'failed',current_setting('t.mz_cur'))) as mz_lapsed \gset
reset role;
update atum_private.matrix_executor_leases set expires_at=current_setting('t.mz_lease_exp')::timestamptz where agent=current_setting('f.agent')::uuid;
select is(:'mz_lapsed'::text,'P0001:matrix_denied:stale_term','M1: even the current term''s token is refused once its lease has lapsed');
select is(pg_temp.settled(current_setting('t.mz_res')::uuid),'open:-:-:-:-','M1: and the reservation is still open');
-- The current term's commit then delivers the answer, and it is charged what it cost.
select set_config('t.mz_commit',pg_temp.err(format('select pg_temp.commit(%s,%L,%s,%L)',current_setting('t.mz_seq'),current_setting('t.mz_f2'),pg_temp.home(),'18200000-0000-4000-8000-0000000000f1')),true);
select is(current_setting('t.mz_commit'),'no error','M1: the current term''s commit is accepted (the zombie did not make it conflict)');
select is(pg_temp.settled(current_setting('t.mz_res')::uuid),'settled:90:3:answered:complete:'||current_setting('t.mz_f2'),'M1: and the answer is charged what it cost, not released as a failure');
select is((pg_temp.queue(current_setting('t.mz_seq')::bigint)).state||':'||(pg_temp.queue(current_setting('t.mz_seq')::bigint)).terminal_reason,'done:answered','M1: the message is answered once');
select is((pg_temp.ledger('$mz')).state||':'||pg_temp.outcome(current_setting('t.mz_f2')),'completed:answered','M1: the ledger row completed as answered');
-- A replay of the completion (already completed) is answered as before, whoever asks: the guard is for a run that is still open.
set local role service_role;
select pg_temp.err(format('select pg_temp.end_inv(%L,%L,%L,%L,3)','$mz',current_setting('t.mz_f2'),'answered',current_setting('t.mz_old'))) as mz_replay \gset
reset role;
select is(:'mz_replay'::text,'no error','M1: an exact replay of the completion is still answered');
select is(pg_temp.money(),(split_part(current_setting('t.mz_money'),'/',1)::bigint-90)||'/'||(split_part(current_setting('t.mz_money'),'/',2)::integer+3),'M1: one answer cost 90 and 3 seconds');
select is(pg_temp.broken(),0::bigint,'M1: every ledger invariant holds');

-- M1 control. The change is for a message that was put back: a message that never was is completed through the route exactly as before.
create temporary table mc on commit drop as select pg_temp.turn('$mc') r;
select set_config('t.mc_fence',(select r->>'fence' from mc),true);
set local role service_role;
select pg_temp.err(format('select pg_temp.end_nolease(%L,%L,%L)','$mc',current_setting('t.mc_fence'),'answered')) as mc_end \gset
reset role;
select is(:'mc_end'::text,'no error','M1 control: a never-put-back message is completed through the route as before (it is not fenced by a lease)');
select is((pg_temp.ledger('$mc')).state,'completed','M1 control: and is completed');
select pg_temp.finish((select (r->>'seq')::bigint from mc));

-- M2. What must keep working: the current term abandons a put-back message that an earlier term had dispatched again.
select set_config('t.mb_money',pg_temp.money(),true);
create temporary table mb on commit drop as select pg_temp.rerun_open('$mb') r;
select set_config('t.mb_old',pg_temp.term()::text,true);
select pg_temp.rotate();                                                      -- a restart: the run above belongs to a term that is gone
select set_config('t.mb_seq',(select r->>'seq' from mb),true), set_config('t.mb_f2',(select r->>'fence2' from mb),true);
set local role service_role;
select pg_temp.err(format('select pg_temp.end_inv(%L,%L,%L,%L)','$mb',current_setting('t.mb_f2'),'failed',current_setting('t.mb_old'))) as mb_zombie \gset
reset role;
select is(:'mb_zombie'::text,'P0001:matrix_denied:stale_term','M2: the term that was replaced cannot complete it');
select is(pg_temp.err(format('select pg_temp.agent(%L)',jsonb_build_object('operation','abandon','seq',(select r->'seq' from mb),'leaseToken',pg_temp.term(),
  'leaseGeneration',pg_temp.gen(),'reason','failed','outbox',pg_temp.outbox('18200000-0000-4000-8000-0000000000f2','status','couldnt_confirm')))),'no error',
  'M2: the current term still abandons it (the agent home completes through the same entry point, with the lease it holds)');
select is(pg_temp.money(),current_setting('t.mb_money'),'M2: which releases the run');
select is((pg_temp.queue(current_setting('t.mb_seq')::bigint)).state,'done','M2: and ends the item');

-- M3. A repeat of a requeue is answered with the recorded result only while the item is where that requeue left it.
create temporary table mr on commit drop as select pg_temp.turn('$mr') r;
select set_config('t.mr_seq',(select r->>'seq' from mr),true), set_config('t.mr_f1',(select r->>'fence' from mr),true);
create temporary table mr1 on commit drop as select pg_temp.requeue(current_setting('t.mr_seq')::bigint,current_setting('t.mr_f1')) r;
select is((select r from mr1),jsonb_build_object('seq',(select r->'seq' from mr),'state','queued','attempt',1),'M3: the message is put back (attempt 1)');
select is(pg_temp.requeue(current_setting('t.mr_seq')::bigint,current_setting('t.mr_f1')),(select r from mr1),'M3: a retry of the lost answer, while it is queued, gets the recorded result');
select pg_temp.take();
select is(pg_temp.requeue(current_setting('t.mr_seq')::bigint,current_setting('t.mr_f1')),(select r from mr1),'M3: and so does one after it was taken again but not dispatched');
create temporary table mrc on commit drop as select pg_temp.inv('claim','$mr') r;
create temporary table mrd on commit drop as select pg_temp.inv('dispatch','$mr',jsonb_build_object('invocationId',(select r->>'invocationId' from mrc))) r;
select pg_temp.agent(jsonb_build_object('operation','dispatched','seq',(select r->'seq' from mr),'leaseToken',pg_temp.term(),'invocationId',(select r->>'invocationId' from mrc)));
select set_config('t.mr_f2',(select r->>'invocationId' from mrc),true);
select is(pg_temp.requeue_err(current_setting('t.mr_seq')::bigint,current_setting('t.mr_f1')),'PT409:matrix_conflict:wrong_state',
  'M3: a retry of the first requeue after the message ran again is obsolete: refused, not answered with a queued item');
select is((pg_temp.queue(current_setting('t.mr_seq')::bigint)).state||':'||(pg_temp.queue(current_setting('t.mr_seq')::bigint)).dispatched||':'||(pg_temp.queue(current_setting('t.mr_seq')::bigint)).requeues,
  'taken:true:1','M3: and it changed nothing (the second run is still dispatched)');
create temporary table mr2 on commit drop as select pg_temp.requeue(current_setting('t.mr_seq')::bigint,current_setting('t.mr_f2'),'side_effect_possible','["write_file"]') r;
select is((select r->>'attempt' from mr2),'2','M3: the second requeue is attempt 2');
select set_config('t.mr_term',pg_temp.term()::text,true), set_config('t.mr_gen',pg_temp.gen()::text,true);
set local role service_role;
select pg_temp.err(format('select pg_temp.svc_a(%L)',jsonb_build_object('operation','requeue','seq',current_setting('t.mr_seq')::bigint,'leaseToken',current_setting('t.mr_term'),
  'leaseGeneration',current_setting('t.mr_gen')::bigint,'invocationId',current_setting('t.mr_f1'),'effect','none','tools','[]'::jsonb))) as mr_stale_first \gset
select pg_temp.svc_a(jsonb_build_object('operation','requeue','seq',current_setting('t.mr_seq')::bigint,'leaseToken',current_setting('t.mr_term'),
  'leaseGeneration',current_setting('t.mr_gen')::bigint,'invocationId',current_setting('t.mr_f2'),'effect','side_effect_possible','tools','["write_file"]'::jsonb)) as mr_repeat_second \gset
reset role;
select is(:'mr_stale_first'::text,'PT409:matrix_conflict:not_taken','M3: service_role: the first requeue''s retry after a second requeue is refused (the item is queued), not answered with attempt 1');
select is(:'mr_repeat_second'::jsonb,(select r from mr2),'M3: service_role: the second requeue''s own retry still gets its recorded result');
select pg_temp.take();
create temporary table mrc3 on commit drop as select pg_temp.inv('claim','$mr') r;
create temporary table mrd3 on commit drop as select pg_temp.inv('dispatch','$mr',jsonb_build_object('invocationId',(select r->>'invocationId' from mrc3))) r;
select pg_temp.agent(jsonb_build_object('operation','dispatched','seq',(select r->'seq' from mr),'leaseToken',pg_temp.term(),'invocationId',(select r->>'invocationId' from mrc3)));
select is(pg_temp.requeue_err(current_setting('t.mr_seq')::bigint,current_setting('t.mr_f2')),'PT409:matrix_conflict:wrong_state','M3: the second requeue''s retry after the third run began is obsolete too');
select ok((pg_temp.commit(current_setting('t.mr_seq')::bigint,(select r->>'invocationId' from mrc3),pg_temp.home(),'18200000-0000-4000-8000-0000000000f3')->>'transactionId') is not null,'M3: the third run is answered');
select is(pg_temp.requeue_err(current_setting('t.mr_seq')::bigint,current_setting('t.mr_f2')),'PT409:matrix_conflict:wrong_state','M3: a retry after the message is done is refused, not answered with a queued item');
select is(pg_temp.requeue_err(current_setting('t.mr_seq')::bigint,current_setting('t.mr_f1')),'PT409:matrix_conflict:wrong_state','M3: and so is the first one''s');
select is((select count(*) from atum_private.cloud_requeues where queue_seq=current_setting('t.mr_seq')::bigint),2::bigint,'M3: the refused retries logged nothing');

-- Historical trial non-reversibility is tested against a real pre-0437 grant
-- by remove-cloud-trial-upgrade-after.sql. Wallet double-refund is exercised in E2.
-- M5. Privileges: nobody but the Shell's role reaches the replaced entry points or the log (the harness is a superuser, so this is a catalog check).
select ok(not has_function_privilege('atum_drive_ingress','atum.cloud_controller_agent(uuid,text,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('ledger_service','atum.cloud_controller_agent(uuid,text,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('atum_drive_ingress','atum.cloud_controller_invocation_result(uuid,uuid,text,text,text,text)','EXECUTE')
  and not has_function_privilege('ledger_service','atum.cloud_controller_invocation_result(uuid,uuid,text,text,text,text)','EXECUTE')
  and not has_function_privilege('atum_drive_ingress','atum.cloud_controller_invocation(uuid,jsonb)','EXECUTE')
  and not has_function_privilege('ledger_service','atum.cloud_controller_invocation(uuid,jsonb)','EXECUTE')
  and has_function_privilege('service_role','atum.cloud_controller_invocation(uuid,jsonb)','EXECUTE')
  and not has_function_privilege('atum_drive_ingress','atum_private.cloud_requeue_credit(uuid)','EXECUTE')
  and not has_function_privilege('atum_drive_ingress','atum.cloud_controller_invocation_pre_0224(uuid,jsonb)','EXECUTE')
  and not has_function_privilege('ledger_service','atum.cloud_controller_invocation_pre_0224(uuid,jsonb)','EXECUTE'),
  'M5: atum_drive_ingress and ledger_service cannot call the agent route, the invocation entry points or the credit');
select ok(not has_table_privilege('atum_drive_ingress','atum_private.cloud_requeues','SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('ledger_service','atum_private.cloud_requeues','SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('service_role','atum_private.cloud_requeues','SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('anon','atum_private.cloud_requeues','SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('authenticated','atum_private.cloud_requeues','SELECT,INSERT,UPDATE,DELETE'),
  'M5: no API role reads or writes the requeue log in any way');

-- ══ Muse follow-up (2026-10-18): the same zombie, against a put-back OCCURRENCE ═════════════════════
-- M6. An occurrence keeps its ID across a requeue and its next dispatch inserts a NEW ledger row keyed by that ID, which every earlier term
-- knows (no `recover` needed) and which carries no requeue count of its own (the count lives on the occurrence). M1's guard looked at the
-- ledger row alone, so a zombie of an earlier term completed the new run through the invocations route (room, `$atum-occurrence-<id>`, the
-- definition's digest, sender ATUM_SCHEDULE) as `failed`, releasing its money; the current term's commit then conflicted and the answer was
-- lost. The guard now asks the occurrence as well, so a put-back item's run is fenced whichever way its ledger row was made. As M1: the
-- calls a zombie makes go through the Shell's entry point as service_role (`\gset`, assertions after `reset role`).
create function pg_temp.end_occ_inv(p_id text,p_outcome text,p_lease text default null,p_compute integer default 0) returns jsonb language sql as $$
  select atum.cloud_controller_operation('16100000-0000-4000-8000-000000000001',repeat('c',64),'invocations',current_setting('f.executor')::uuid,
    jsonb_build_object('operation','complete','executorId',current_setting('f.executor'),'roomId','!cron:test','eventId','$atum-occurrence-'||p_id,
      'requestHash',repeat('9',64),'senderDevice','ATUM_SCHEDULE','protocol',3,'admission','automatic','invocationId',p_id,'outcome',p_outcome,
      'usage',jsonb_build_object('computeSeconds',p_compute))
    ||case when p_lease is null then '{}'::jsonb else jsonb_build_object('leaseToken',p_lease) end) $$;
create function pg_temp.occ_ledger(p_id text) returns atum.matrix_invocations language sql as $$
  select i from atum.matrix_invocations i where i.agent=current_setting('f.agent')::uuid and i.fence=p_id::uuid $$;
-- An occurrence dispatched, put back (by the next term when p_restart, else by the same one) and dispatched again; returns what the cases need.
create function pg_temp.occ_rerun_open(p_schedule text,p_restart boolean default true) returns jsonb language plpgsql as $$
declare t jsonb; d jsonb;
begin
  t:=pg_temp.occ_turn(p_schedule);
  if p_restart then perform pg_temp.rotate(); end if;
  perform pg_temp.requeue((t->>'seq')::bigint,t->>'id','read_only','["read_file"]',true);
  perform pg_temp.take();
  d:=pg_temp.occ('dispatch',jsonb_build_object('occurrenceId',t->>'id'));
  perform pg_temp.agent(jsonb_build_object('operation','dispatched','seq',(t->>'seq')::bigint,'leaseToken',pg_temp.term(),'invocationId',t->>'id'));
  return jsonb_build_object('seq',(t->>'seq')::bigint,'id',t->>'id','reservation',d->'budget'->>'reservationId');
end $$;

select set_config('t.pz_old',pg_temp.term()::text,true);                     -- the earlier term's lease token (what a zombie of it holds)
select set_config('t.pz_money',pg_temp.money(),true);
create temporary table pz on commit drop as select pg_temp.occ_rerun_open('o-pz') r;
select set_config('t.pz_seq',(select r->>'seq' from pz),true), set_config('t.pz_id',(select r->>'id' from pz),true), set_config('t.pz_res',(select r->>'reservation' from pz),true);
select pg_temp.call(current_setting('t.pz_res')::uuid,'m-pz',300,90);
select set_config('t.pz_held',pg_temp.money(),true);
select isnt(current_setting('t.pz_old'),pg_temp.term()::text,'M6: the zombie''s lease token is an earlier term''s: it is not the current one');
select is((pg_temp.occ_ledger(current_setting('t.pz_id'))).state||':'||(pg_temp.occ_ledger(current_setting('t.pz_id'))).requeues||'/'||(pg_temp.occurrence(current_setting('t.pz_id'))).requeues,
  'dispatched:0/1','M6: the new run''s ledger row is keyed by the occurrence''s ID and has no requeue count of its own (the occurrence holds it: why M1''s guard missed it)');
set local role service_role;
select pg_temp.err(format('select pg_temp.end_occ_inv(%L,%L,%L)',current_setting('t.pz_id'),'failed',current_setting('t.pz_old'))) as pz_old_failed \gset
select pg_temp.err(format('select pg_temp.end_occ_inv(%L,%L,%L)',current_setting('t.pz_id'),'answered',current_setting('t.pz_old'))) as pz_old_answered \gset
select pg_temp.err(format('select pg_temp.end_occ_inv(%L,%L)',current_setting('t.pz_id'),'failed')) as pz_none_failed \gset
select pg_temp.err(format('select pg_temp.end_occ_inv(%L,%L,%L)',current_setting('t.pz_id'),'failed',gen_random_uuid()::text)) as pz_random_failed \gset
reset role;
select is(:'pz_old_failed'::text,'P0001:matrix_denied:stale_term','M6: a process of the earlier term cannot end a put-back occurrence''s new run as failed');
select is(:'pz_old_answered'::text,'P0001:matrix_denied:stale_term','M6: nor as answered');
select is(:'pz_none_failed'::text,'P0001:matrix_denied:stale_term','M6: a caller that names no lease is refused');
select is(:'pz_random_failed'::text,'P0001:matrix_denied:stale_term','M6: and so is one that names a lease that was never granted');
select is((pg_temp.occ_ledger(current_setting('t.pz_id'))).state,'dispatched','M6: the new run''s ledger row is still dispatched');
select is(pg_temp.settled(current_setting('t.pz_res')::uuid),'open:-:-:-:-','M6: its reservation is still open');
select is(pg_temp.money(),current_setting('t.pz_held'),'M6: and its money is still held');
select is((pg_temp.occurrence(current_setting('t.pz_id'))).state||'/'||(pg_temp.queue(current_setting('t.pz_seq')::bigint)).state||':'||(pg_temp.queue(current_setting('t.pz_seq')::bigint)).dispatched,
  'dispatched/taken:true','M6: the occurrence and its queue item are untouched, for the term that holds them');
-- The current term's commit then delivers the answer, and it is charged what it cost.
select set_config('t.pz_commit',pg_temp.err(format('select pg_temp.commit(%s,%L,%s,%L,null,null,true)',current_setting('t.pz_seq'),current_setting('t.pz_id'),pg_temp.home(),'18200000-0000-4000-8000-0000000000f4')),true);
select is(current_setting('t.pz_commit'),'no error','M6: the current term''s commit is accepted (the zombie did not make it conflict)');
select is(pg_temp.settled(current_setting('t.pz_res')::uuid),'settled:90:3:answered:complete:'||current_setting('t.pz_id'),'M6: and the answer is charged what it cost, not released as a failure');
select is((pg_temp.occurrence(current_setting('t.pz_id'))).state||':'||(pg_temp.occurrence(current_setting('t.pz_id'))).outcome,'completed:answered','M6: the occurrence is answered once');
select is((pg_temp.queue(current_setting('t.pz_seq')::bigint)).state||':'||(pg_temp.queue(current_setting('t.pz_seq')::bigint)).terminal_reason,'done:answered','M6: and its queue item is done');
select is((pg_temp.occ_ledger(current_setting('t.pz_id'))).state||':'||pg_temp.outcome(current_setting('t.pz_id')),'completed:answered','M6: the ledger row completed as answered');
-- A replay of the completion (already completed) is answered as before, whoever asks.
set local role service_role;
select pg_temp.err(format('select pg_temp.end_occ_inv(%L,%L,%L,3)',current_setting('t.pz_id'),'answered',current_setting('t.pz_old'))) as pz_replay \gset
reset role;
select is(:'pz_replay'::text,'no error','M6: an exact replay of the completion is still answered');
select is(pg_temp.money(),(split_part(current_setting('t.pz_money'),'/',1)::bigint-90)||'/'||(split_part(current_setting('t.pz_money'),'/',2)::integer+3),'M6: one answer cost 90 and 3 seconds');
select is(pg_temp.broken(),0::bigint,'M6: every ledger invariant holds');

-- M6 control 1. The agent's CURRENT lease still completes a put-back occurrence's run through the route (as it does a put-back message's),
-- and the agent home's commit then finds the work done and settles the occurrence.
create temporary table pc on commit drop as select pg_temp.occ_rerun_open('o-pc',false) r;
select set_config('t.pc_seq',(select r->>'seq' from pc),true), set_config('t.pc_id',(select r->>'id' from pc),true), set_config('t.pc_term',pg_temp.term()::text,true);
set local role service_role;
select pg_temp.err(format('select pg_temp.end_occ_inv(%L,%L,%L,3)',current_setting('t.pc_id'),'answered',current_setting('t.pc_term'))) as pc_end \gset
reset role;
select is(:'pc_end'::text,'no error','M6 control: the current lease completes a put-back occurrence''s run through the route');
select is((pg_temp.occ_ledger(current_setting('t.pc_id'))).state,'completed','M6 control: and the ledger row is completed');
select is(pg_temp.err(format('select pg_temp.commit(%s,%L,%s,%L,null,null,true)',current_setting('t.pc_seq'),current_setting('t.pc_id'),pg_temp.home(),'18200000-0000-4000-8000-0000000000f5')),
  'no error','M6 control: the agent home''s commit then settles the occurrence');
select is((pg_temp.occurrence(current_setting('t.pc_id'))).state||':'||(pg_temp.occurrence(current_setting('t.pc_id'))).outcome,'completed:answered','M6 control: which is answered');

-- M6 control 2. An occurrence that was never put back is completed through the route with no lease, exactly as before.
create temporary table pn on commit drop as select pg_temp.occ_turn('o-pn') r;
select set_config('t.pn_seq',(select r->>'seq' from pn),true), set_config('t.pn_id',(select r->>'id' from pn),true);
set local role service_role;
select pg_temp.err(format('select pg_temp.end_occ_inv(%L,%L,null,3)',current_setting('t.pn_id'),'answered')) as pn_end \gset
reset role;
select is(:'pn_end'::text,'no error','M6 control: a never-put-back occurrence''s run is completed through the route with no lease, as before');
select is((pg_temp.occ_ledger(current_setting('t.pn_id'))).state,'completed','M6 control: and is completed');
select pg_temp.commit(current_setting('t.pn_seq')::bigint,current_setting('t.pn_id'),pg_temp.home(),'18200000-0000-4000-8000-0000000000f6',null,null,true);

-- ══ As the Shell calls them: service_role ═══════════════════════════════════════════════════════
-- Every entry point is SECURITY DEFINER, but a table, column or helper one of them touches that is not granted to the definer's
-- callers only shows in production (it broke CI twice on 2026-10-17). The harness runs as a superuser, so the calls below run under
-- the role, capture their results with \gset and are asserted after `reset role`. Nothing here reads a private table as the role.
create temporary table v1 on commit drop as select pg_temp.turn('$v1') r;            -- dispatched under term T1
select pg_temp.rotate();                                                              -- T2
create temporary table v2 on commit drop as select pg_temp.agent(pg_temp.matrix('$v2')) r;
select pg_temp.take();                                                                -- v2 taken by T2, never dispatched
select pg_temp.rotate();                                                              -- T3
select set_config('t.svc_term',pg_temp.term()::text,true);
select set_config('t.svc_gen',pg_temp.gen()::text,true);
create temporary table vo_claim on commit drop as select pg_temp.occ('claim',jsonb_build_object('scheduleId','o-svc','occurrenceAt',floor(extract(epoch from clock_timestamp())*1000)::bigint-1000,
  'definitionDigest',repeat('9',64),'catchupWindowMs',1800000,'roomId','!cron:test')) r;
create temporary table vo on commit drop as select pg_temp.agent(jsonb_build_object('operation','enqueue','source','occurrence','occurrenceId',(select r->>'occurrenceId' from vo_claim),
  'origin','{"kind":"schedule"}'::jsonb)) r;
create function pg_temp.svc(p_input jsonb) returns jsonb language sql as $$
  select atum.cloud_controller_agent('16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
    jsonb_build_object('executorId',current_setting('f.executor'))||p_input) $$;
create function pg_temp.svc_inv(p_op text,p_event text,p_extra jsonb default '{}') returns jsonb language sql as $$
  select atum.cloud_controller_operation('16100000-0000-4000-8000-000000000001',repeat('c',64),'invocations',current_setting('f.executor')::uuid,
    jsonb_build_object('operation',p_op,'executorId',current_setting('f.executor'),'roomId','!rq:test','eventId',p_event,'requestHash',repeat('5',64),
      'senderDevice','PHONE4TQ2N','protocol',3)||case when p_op in ('claim','dispatch') then jsonb_build_object('admission','automatic','leaseToken',current_setting('t.svc_term')) else '{}'::jsonb end||p_extra) $$;
select set_config('t.v1_seq',(select r->>'seq' from v1),true), set_config('t.v1_fence',(select r->>'fence' from v1),true),
  set_config('t.v2_seq',(select r->>'seq' from v2),true), set_config('t.vo_seq',(select r->>'seq' from vo),true),
  set_config('t.vo_id',(select r->>'occurrenceId' from vo_claim),true);
set local role service_role;
select pg_temp.svc(jsonb_build_object('operation','take','leaseToken',current_setting('t.svc_term'))) as svc_take \gset
select pg_temp.svc(jsonb_build_object('operation','release','seq',current_setting('t.v2_seq')::bigint,'leaseToken',current_setting('t.svc_term'))) as svc_release \gset
select pg_temp.svc(jsonb_build_object('operation','requeue','seq',current_setting('t.v1_seq')::bigint,'leaseToken',current_setting('t.svc_term'),'leaseGeneration',current_setting('t.svc_gen')::bigint,
  'invocationId',current_setting('t.v1_fence'),'effect','read_only','tools','["read_file"]'::jsonb)) as svc_requeue \gset
select pg_temp.svc(jsonb_build_object('operation','requeue','seq',current_setting('t.v1_seq')::bigint,'leaseToken',current_setting('t.svc_term'),'leaseGeneration',current_setting('t.svc_gen')::bigint,
  'invocationId',current_setting('t.v1_fence'),'effect','read_only','tools','["read_file"]'::jsonb)) as svc_replay \gset
select atum.cloud_controller_occurrence('16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
  jsonb_build_object('operation','dispatch','executorId',current_setting('f.executor'),'protocol',3,'leaseToken',current_setting('t.svc_term'),'occurrenceId',current_setting('t.vo_id'))) as svc_occ_dispatch \gset
select pg_temp.svc(jsonb_build_object('operation','dispatched','seq',current_setting('t.vo_seq')::bigint,'leaseToken',current_setting('t.svc_term'),'invocationId',current_setting('t.vo_id'))) as svc_occ_marked \gset
select pg_temp.svc(jsonb_build_object('operation','requeue','seq',current_setting('t.vo_seq')::bigint,'leaseToken',current_setting('t.svc_term'),'leaseGeneration',current_setting('t.svc_gen')::bigint,
  'occurrenceId',current_setting('t.vo_id'),'effect','none','tools','[]'::jsonb)) as svc_occ_requeue \gset
select pg_temp.svc(jsonb_build_object('operation','take','leaseToken',current_setting('t.svc_term'))) as svc_take2 \gset
select pg_temp.svc_inv('claim','$v1') as svc_claim \gset
select pg_temp.svc_inv('recover','$v1') as svc_recover \gset
select pg_temp.svc_inv('dispatch','$v1',jsonb_build_object('invocationId',(:'svc_claim'::jsonb)->>'invocationId')) as svc_dispatch \gset
select pg_temp.svc(jsonb_build_object('operation','dispatched','seq',current_setting('t.v1_seq')::bigint,'leaseToken',current_setting('t.svc_term'),'invocationId',(:'svc_claim'::jsonb)->>'invocationId')) as svc_marked \gset
reset role;
select is((:'svc_take'::jsonb)->'item'->>'seq',(select r->>'seq' from vo),'service_role takes: the queued occurrence (the stale items are listed)');
select ok(((:'svc_take'::jsonb)->'stale') @> jsonb_build_array((select r->'seq' from v1),(select r->'seq' from v2)),'and sees the two stale items');
select is(:'svc_release'::jsonb,'{"ok":true}'::jsonb,'service_role releases the earlier term''s undispatched item');
select is(:'svc_requeue'::jsonb,jsonb_build_object('seq',(select r->'seq' from v1),'state','queued','attempt',1),'service_role puts back the earlier term''s dispatched item');
select is(:'svc_replay'::jsonb,:'svc_requeue'::jsonb,'and a repeat answers with the recorded result');
select is((:'svc_occ_dispatch'::jsonb)->>'state','dispatched','service_role dispatches an occurrence');
select is(:'svc_occ_marked'::jsonb,'{"ok":true}'::jsonb,'and marks it');
select is(:'svc_occ_requeue'::jsonb,jsonb_build_object('seq',(select r->'seq' from vo),'state','queued','attempt',1),'puts it back');
select is((:'svc_take2'::jsonb)->'item'->>'seq',(select r->>'seq' from v1),'service_role takes the put-back message first');
select is((:'svc_claim'::jsonb)->'resume','{"attempt":1,"effect":"read_only","tools":["read_file"]}'::jsonb,'its claim, through the route''s entry point, carries resume');
select is((:'svc_recover'::jsonb)->'resume'->>'attempt','1','its recover too');
select is((:'svc_dispatch'::jsonb)->'resume'->>'effect','read_only','and its dispatch');
select is((:'svc_dispatch'::jsonb)->>'state','dispatched','which is admitted');
select is(:'svc_marked'::jsonb,'{"ok":true}'::jsonb,'and marked');
-- A restart, then service_role commits the dispatched item the earlier term left.
select pg_temp.rotate();
select set_config('t.svc_term',pg_temp.term()::text,true);
select set_config('t.svc_gen',pg_temp.gen()::text,true);
set local role service_role;
select pg_temp.svc(jsonb_build_object('operation','commit','seq',current_setting('t.v1_seq')::bigint,'leaseToken',current_setting('t.svc_term'),'leaseGeneration',current_setting('t.svc_gen')::bigint,
  'invocationId',(:'svc_claim'::jsonb)->>'invocationId','outcome','answered','usage',jsonb_build_object('computeSeconds',2),
  'expectedGeneration',coalesce((select 0),0),'outbox',jsonb_build_object('outboxId','18200000-0000-4000-8000-0000000000c1','kind','answer','bodySha256',repeat('0b',32),
    'bodyKey','v1/'||current_setting('f.owner')||'/'||current_setting('f.agent')||'/outbox/18200000-0000-4000-8000-0000000000c1'))) as svc_commit \gset
reset role;
select ok(((:'svc_commit'::jsonb)->>'transactionId') is not null,'service_role commits an earlier term''s dispatched item (adopt)');
-- The put-back occurrence, taken after the released message is dropped, is admitted with resume through the occurrence entry point.
select pg_temp.take();
select pg_temp.agent(jsonb_build_object('operation','abandon','seq',(select r->'seq' from v2),'leaseToken',pg_temp.term(),'leaseGeneration',pg_temp.gen(),'reason','unfunded',
  'outbox',pg_temp.outbox('18200000-0000-4000-8000-0000000000c2','status','unfunded')));
select pg_temp.take();
set local role service_role;
select atum.cloud_controller_occurrence('16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
  jsonb_build_object('operation','dispatch','executorId',current_setting('f.executor'),'protocol',3,'leaseToken',current_setting('t.svc_term'),'occurrenceId',current_setting('t.vo_id'))) as svc_occ_dispatch2 \gset
reset role;
select is((:'svc_occ_dispatch2'::jsonb)->'resume','{"attempt":1,"effect":"none","tools":[]}'::jsonb,'service_role dispatches the put-back occurrence and sees its resume facts');
select is((:'svc_occ_dispatch2'::jsonb)->>'state','dispatched','admitted again');
select * from finish();
rollback;
