begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
-- The off-switch suite deliberately begins with 0224's unsaved compatibility
-- state. 0361's product defaults are covered by its own pgTAP suite.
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
-- `f.invocation` runs under that term (offer 161: 3,000 model micro-Protons and 120 compute seconds; each
-- turn reserves 600 and 60).

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text; v_detail text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text,v_detail=pg_exception_detail;
  return v_state||':'||v_msg||coalesce(':'||nullif(v_detail,''),'');
end $$;
create function pg_temp.term() returns uuid language sql as $$
  select token from atum_private.matrix_executor_leases where agent=current_setting('f.agent')::uuid
$$;
create function pg_temp.cloud_acquire(p_token text default null) returns jsonb language sql as $$
  select atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',jsonb_strip_nulls(jsonb_build_object(
    'operation','acquire','executorId',current_setting('f.executor'),'protocol',3,'leaseToken',p_token,
    'readiness',jsonb_build_object('runtimeRevision','64d4840438','capabilities','["browser","files","models","shell"]'::jsonb,'definitionRevision',7))))
$$;
create function pg_temp.cloud_release() returns jsonb language sql as $$
  select atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',jsonb_build_object(
    'operation','release','executorId',current_setting('f.executor'),'protocol',3,'leaseToken',pg_temp.term()))
$$;
create function pg_temp.local_acquire(p_executor uuid,p_token text default null) returns jsonb language sql as $$
  select atum.matrix_executor_lease(current_setting('f.owner')::uuid,jsonb_strip_nulls(jsonb_build_object(
    'operation','acquire','executorId',p_executor,'protocol',2,'leaseToken',p_token)))
$$;
create function pg_temp.status() returns jsonb language sql as $$
  select atum.matrix_execution_status(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid)
$$;
create function pg_temp.policy(p_request uuid,p_revision bigint,p_order jsonb,p_disabled jsonb) returns jsonb
language sql as $$
  select atum.matrix_execution_policy_write(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
    jsonb_build_object('requestId',p_request,'expectedRevision',p_revision,'order',p_order,'disabled',p_disabled))
$$;
create function pg_temp.policy_next(p_request uuid,p_order jsonb,p_disabled jsonb) returns jsonb language sql as $$
  select pg_temp.policy(p_request,coalesce((select revision from atum_private.matrix_execution_policies where agent=current_setting('f.agent')::uuid),0),p_order,p_disabled)
$$;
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
create function pg_temp.mode() returns text language sql as $$
  select answering_mode from atum.matrix_agents where principal=current_setting('f.agent')::uuid
$$;
create function pg_temp.reservation(p_key text) returns atum.cloud_admission_reservations language sql as $$
  select r from atum.cloud_admission_reservations r where r.idempotency_key=p_key
$$;
-- One cloud turn on the agent's current term: claim, dispatch, at most one model call, complete.
create function pg_temp.inv(p_op text,p_event text,p_extra jsonb default '{}') returns jsonb language sql as $$
  select atum.cloud_controller_invocation('16100000-0000-4000-8000-000000000001',jsonb_build_object(
    'operation',p_op,'executorId',current_setting('f.executor'),'roomId','!bill:test','eventId',p_event,'requestHash',repeat('a',64),
    'senderDevice','OWNER','protocol',3,'admission','automatic','leaseToken',pg_temp.term()::text)||p_extra)
$$;
create function pg_temp.turn(p_event text,p_call jsonb,p_outcome text,p_seconds integer) returns jsonb language plpgsql as $$
declare c jsonb; d jsonb; v_res uuid; v_inv uuid; v_done jsonb;
begin
  c:=pg_temp.inv('claim',p_event); v_inv:=(c->>'invocationId')::uuid;
  d:=pg_temp.inv('dispatch',p_event,jsonb_build_object('invocationId',v_inv));
  v_res:=(d->'budget'->>'reservationId')::uuid;
  if p_call is not null then
    perform atum.cloud_admission_model_reserve(v_res,'m-'||p_event,'default',(p_call->>'ceiling')::bigint);
    if p_call ? 'charge' then perform atum.cloud_admission_charge(v_res,'m-'||p_event,(p_call->>'charge')::bigint); end if;
  end if;
  v_done:=pg_temp.inv('complete',p_event,jsonb_build_object('invocationId',v_inv,'outcome',p_outcome,
    'usage',jsonb_build_object('computeSeconds',p_seconds)));
  return jsonb_build_object('invocation',v_inv,'reservation',v_res,'done',v_done);
end $$;

-- ── Shapes and privileges ──────────────────────────────────────────────────────────────
select ok((select bool_and(c.relrowsecurity) from pg_class c where c.oid in (
    'atum_private.matrix_failover_policy'::regclass,'atum_private.matrix_watchdog_holds'::regclass,'atum_private.matrix_watchdog_events'::regclass))
  and not has_table_privilege('service_role','atum_private.matrix_failover_policy','SELECT')
  and not has_table_privilege('service_role','atum_private.matrix_watchdog_holds','SELECT')
  and not has_table_privilege('service_role','atum_private.matrix_watchdog_events','SELECT'),
  'the failover policy, the holds and the events are private RLS tables');
select ok(has_function_privilege('service_role','atum.matrix_execution_policy_off(uuid,uuid,jsonb)','EXECUTE')
    and not has_function_privilege('anon','atum.matrix_execution_policy_off(uuid,uuid,jsonb)','EXECUTE')
    and not has_function_privilege('authenticated','atum.matrix_execution_policy_off(uuid,uuid,jsonb)','EXECUTE')
    and not has_function_privilege('ledger_service','atum.matrix_execution_policy_off(uuid,uuid,jsonb)','EXECUTE'),
  'only the service composition reaches the off switch');
select ok(not has_function_privilege('service_role','atum.cloud_watchdog_run(boolean)','EXECUTE')
    and not has_function_privilege('authenticated','atum.cloud_watchdog_run(boolean)','EXECUTE')
    and not has_function_privilege('anon','atum.cloud_watchdog_run(boolean)','EXECUTE')
    and not has_function_privilege('ledger_service','atum.cloud_watchdog_run(boolean)','EXECUTE'),
  'no API role reaches the watchdog: pg_cron (the job owner) and an operator do');
select ok(not exists(select 1 from unnest(array[
    'atum_private.matrix_lease_attempts_streak()','atum_private.matrix_execution_dwelled(uuid,timestamptz)',
    'atum_private.matrix_watchdog_held(uuid,text,timestamptz)','atum_private.matrix_policy_cloud_first(uuid,uuid)',
    'atum_private.matrix_execution_lapse(uuid,uuid,jsonb,boolean)','atum_private.cloud_outcome_undelivered(text)',
    'atum_private.matrix_policy_answering_sync(uuid,uuid)','atum_private.cloud_admission_settle_outcome(uuid,text,jsonb,integer,text)',
    'atum_private.matrix_cloud_turn_in_flight(uuid,timestamptz)','atum_private.cloud_watchdog_release_turn(uuid,uuid)',
    'atum_private.cloud_holder_idle_since(uuid,uuid,uuid)','atum_private.cloud_answer_published(uuid)'
  ]) f(sig) where has_function_privilege('service_role',f.sig::regprocedure,'EXECUTE')
    or has_function_privilege('authenticated',f.sig::regprocedure,'EXECUTE')),
  'the new private helpers are reachable by no API role');
select ok(has_function_privilege('service_role','atum.matrix_execution_policy_write(uuid,uuid,jsonb)','EXECUTE')
    and not has_function_privilege('service_role','atum.cloud_controller_invocation_pre_0224(uuid,jsonb)','EXECUTE')
    and not has_function_privilege('service_role','atum_private.cloud_occurrence_complete(uuid,uuid,text,integer)','EXECUTE')
    and not has_function_privilege('service_role','atum_private.matrix_execution_desired(uuid,uuid)','EXECUTE'),
  'the replaced bodies keep the privileges they had');
select is((select watchdog_enabled::text||':'||stall_minutes||':'||hold_minutes||':'||dwell_minutes||':'||max_agents_per_run
  from atum_private.matrix_failover_policy where singleton),'false:3:10:5:20','the tuning defaults are the plan''s numbers and the watchdog starts off');

-- ══ (f) Billing: a turn that ends without a delivered answer releases its reservation ═════════════
select is(pg_temp.avail(),2400::bigint,'the fixture turn holds its 600 micro-Protons of the 3,000 grant');
select is(pg_temp.compute(),'60:0','and its 60 compute seconds');
select ok(atum_private.cloud_outcome_undelivered('failed') and atum_private.cloud_outcome_undelivered('uncertain'),
  'failed and uncertain are the undelivered outcomes: the platform ended the turn with nothing to show for it');
select ok(not atum_private.cloud_outcome_undelivered('stopped'),
  'stopped is not: the owner chose to end the turn and what it already spent is still spent (owner decision 2026-10-17)');
select ok(not atum_private.cloud_outcome_undelivered('answered') and not atum_private.cloud_outcome_undelivered(null)
    and not atum_private.cloud_outcome_undelivered('some_future_outcome'),
  'answered is delivered, and an unclassified outcome is charged as before');

-- T1, the fixture's turn, answered: charged exactly as before (one 100 call), outcome recorded.
create temporary table t1 on commit drop as select r.id res from atum.cloud_admission_reservations r
  join atum_private.cloud_model_grants g on g.reservation=r.id where g.invocation=current_setting('f.invocation')::uuid;
select atum.cloud_admission_model_reserve((select res from t1),'m-t1','default',300);
select atum.cloud_admission_charge((select res from t1),'m-t1',100);
select atum.cloud_controller_invocation('16100000-0000-4000-8000-000000000001',jsonb_build_object('operation','complete','executorId',current_setting('f.executor'),
  'protocol',3,'admission','automatic','leaseToken',pg_temp.term()::text,'roomId','!files:test','eventId','$files','requestHash',repeat('a',64),
  'senderDevice','OWNER','invocationId',current_setting('f.invocation'),'outcome','answered','usage',jsonb_build_object('computeSeconds',30)));
select is((select settled_model_micro_protons||':'||settled_compute_seconds||':'||settled_outcome from atum.cloud_admission_reservations where id=(select res from t1)),
  '100:30:answered','an answered turn is charged what its calls cost and its measured seconds, exactly as before');
select is(pg_temp.avail(),2900::bigint,'the other 500 of its ceiling went back to the grant');
select is(pg_temp.compute(),'0:30','and 30 compute seconds are used');
update atum.matrix_invocations set published_event='$t1-published' where fence=current_setting('f.invocation')::uuid;

-- T2, failed after a 250 call: nothing is charged, nothing of the compute is used, the outcome is recorded.
create temporary table t2 on commit drop as select pg_temp.turn('$t2','{"ceiling":400,"charge":250}','failed',45) r;
select is((select settled_model_micro_protons||':'||settled_compute_seconds||':'||settled_outcome||':'||state
  from atum.cloud_admission_reservations where id=(select (r->>'reservation')::uuid from t2)),'0:0:failed:settled',
  'a failed turn settles at 0 Protons and 0 compute seconds');
select is(pg_temp.avail(),2900::bigint,'its whole ceiling went back: the grant is where it was before the turn');
select is(pg_temp.compute(),'0:30','and its compute hold went back without being used');
select is((select charged_micro_protons from atum.cloud_admission_model_calls where reservation=(select (r->>'reservation')::uuid from t2)),250::bigint,
  'the model call row still records what the gateway charged (the settlement is what changed)');
select is((select outcome||':'||compute_seconds from atum_private.cloud_invocation_outcomes where invocation=(select (r->>'invocation')::uuid from t2)),'failed:45',
  'the outcome is recorded as before');
select is((select (r->'done'->>'outcome') from t2),'failed','and the completion answers with it');
-- A replay of the same completion neither charges nor releases twice, and answers with what was recorded.
create temporary table t2_replay on commit drop as select pg_temp.inv('complete','$t2',jsonb_build_object('invocationId',(select r->>'invocation' from t2),'outcome','failed',
  'usage',jsonb_build_object('computeSeconds',45))) r;
select is(pg_temp.avail()||':'||pg_temp.compute(),'2900:0:30','a replayed completion changes nothing');
select is((select r->>'outcome' from t2_replay),'failed','and answers with the outcome that was recorded');
-- Review fix 6: the outcome is part of the settlement.  A repeat that names another outcome is a request_conflict, not a
-- silent replay of the first, and it changes nothing: the ledger, the outcome row and the reservation stay as they were.
select is(pg_temp.err(format($q$select pg_temp.inv('complete','$t2',jsonb_build_object('invocationId',%L,'outcome','answered','usage',jsonb_build_object('computeSeconds',45)))$q$,
  (select r->>'invocation' from t2))),'P0001:cloud_request_conflict','a failed turn cannot be re-completed as answered: request_conflict');
select is(pg_temp.avail()||':'||pg_temp.compute()||':'||(select outcome from atum_private.cloud_invocation_outcomes where invocation=(select (r->>'invocation')::uuid from t2))
  ||':'||(select settled_outcome from atum.cloud_admission_reservations where id=(select (r->>'reservation')::uuid from t2)),'2900:0:30:failed:failed',
  'and the refused repeat changed neither the funds, nor the recorded outcome, nor the reservation');
select is(pg_temp.err(format($q$select pg_temp.inv('complete','$t2',jsonb_build_object('invocationId',%L,'outcome','uncertain','usage',jsonb_build_object('computeSeconds',45)))$q$,
  (select r->>'invocation' from t2))),'P0001:cloud_request_conflict','nor as uncertain: the fingerprint carries the outcome');
select is(pg_temp.err(format($q$select atum_private.cloud_admission_settle_outcome(%L,'complete:'||%L,'[{"requestKey":"m-$t2","chargedMicroProtons":250}]'::jsonb,45,'answered')$q$,
  (select r->>'reservation' from t2),(select r->>'invocation' from t2))),'P0001:cloud_request_conflict',
  'the settlement itself refuses a repeat with another outcome (same key, receipts and seconds)');

-- T3 uncertain with a call allocated but never billed; T4 stopped with no call at all.
create temporary table t3 on commit drop as select pg_temp.turn('$t3','{"ceiling":400}','uncertain',12) r;
select is((select settled_model_micro_protons||':'||settled_compute_seconds||':'||settled_outcome from atum.cloud_admission_reservations
  where id=(select (r->>'reservation')::uuid from t3)),'0:0:uncertain','an uncertain turn is released even with a call that was never billed');
-- Cross-family review (10-17), should-fix: a released turn must not mark its calls "charged".  The settlement releases the
-- reservation; the model-call rows keep what the gateway recorded (nothing, for a call that was never billed).
select is((select charged_micro_protons from atum.cloud_admission_model_calls where reservation=(select (r->>'reservation')::uuid from t3)),null::bigint,
  'a released turn leaves its never-billed call row unbilled (it is not marked charged at its ceiling)');
select is(pg_temp.err(format($q$select pg_temp.inv('complete','$t3',jsonb_build_object('invocationId',%L,'outcome','uncertain','usage',jsonb_build_object('computeSeconds',12)))$q$,
  (select r->>'invocation' from t3))),'no error','and the same completion still replays against the unbilled row');
select is((select charged_micro_protons from atum.cloud_admission_model_calls where reservation=(select (r->>'reservation')::uuid from t3)),null::bigint,
  'without marking it');
create temporary table t4 on commit drop as select pg_temp.turn('$t4',null,'stopped',3) r;
select is((select settled_model_micro_protons||':'||settled_compute_seconds||':'||settled_outcome from atum.cloud_admission_reservations
  where id=(select (r->>'reservation')::uuid from t4)),'0:3:stopped',
  'a stopped turn settles on what it used, not at zero: no model call, so no Protons, but its 3 measured seconds');
select is(pg_temp.avail()||':'||pg_temp.compute(),'2900:0:33','after a failed, an uncertain and a stopped turn the owner has paid only for the stopped turn''s seconds');
-- T5 answered with an unbilled call: still charged at the call's ceiling (the existing conservative rule).
create temporary table t5 on commit drop as select pg_temp.turn('$t5','{"ceiling":400}','answered',20) r;
select is((select settled_model_micro_protons||':'||settled_compute_seconds||':'||settled_outcome from atum.cloud_admission_reservations
  where id=(select (r->>'reservation')::uuid from t5)),'400:20:answered','an answered turn with an unbilled call is charged at its ceiling, as before');
select is((select charged_micro_protons from atum.cloud_admission_model_calls where reservation=(select (r->>'reservation')::uuid from t5)),400::bigint,
  'and its call row is marked charged at that ceiling (only the charged branch marks rows)');
select is(pg_temp.avail()||':'||pg_temp.compute(),'2500:0:53','and only that turn was charged');
update atum.matrix_invocations set published_event='$t5-published' where fence=(select (r->>'invocation')::uuid from t5);
-- T6 (review fix 7): the owner stops a turn that had already billed a call.  "Charge for what's used before stop":
-- the billed 250 and the measured 45 seconds are charged; only the rest of the ceiling goes back.
update ledger.cloud_trial_grants set compute_total=100000 where owner=current_setting('f.owner')::uuid;
create temporary table t6 on commit drop as select pg_temp.turn('$t6','{"ceiling":400,"charge":250}','stopped',45) r;
select is((select settled_model_micro_protons||':'||settled_compute_seconds||':'||settled_outcome||':'||state from atum.cloud_admission_reservations
  where id=(select (r->>'reservation')::uuid from t6)),'250:45:stopped:settled','a stopped turn that billed a call is charged the receipts and its measured seconds');
select is(pg_temp.avail()||':'||pg_temp.compute(),'2250:0:98','the grant paid 250 and 45 seconds for it; the other 350 of its ceiling went back');
select is((select r->'done'->>'outcome' from t6),'stopped','and the completion answers with the outcome that was recorded');
update atum.matrix_invocations set published_event='$t6-published' where fence=(select (r->>'invocation')::uuid from t6);
-- A stopped turn with a call that was allocated and never billed: accounted at its reserved maximum, never zero (spec 6.1).
create temporary table t7 on commit drop as select pg_temp.turn('$t7','{"ceiling":300}','stopped',10) r;
select is((select settled_model_micro_protons||':'||settled_compute_seconds from atum.cloud_admission_reservations where id=(select (r->>'reservation')::uuid from t7)),'300:10',
  'a stop with an unbilled call is accounted at that call''s reserved maximum, never treated as zero');
select is((select charged_micro_protons from atum.cloud_admission_model_calls where reservation=(select (r->>'reservation')::uuid from t7)),300::bigint,
  'and its call row is marked charged at that maximum');
select is(pg_temp.avail()||':'||pg_temp.compute(),'1950:0:108','and the grant moved by exactly that');
update atum.matrix_invocations set published_event='$t7-published' where fence=(select (r->>'invocation')::uuid from t7);

-- A scheduled occurrence is a turn too (0181).
create function pg_temp.occ(p_input jsonb) returns jsonb language sql as $$
  select atum.cloud_controller_occurrence('16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
    jsonb_build_object('executorId',current_setting('f.executor'),'protocol',3)||p_input) $$;
create temporary table oc on commit drop as select pg_temp.occ(jsonb_build_object('operation','claim','leaseToken',pg_temp.term()::text,
  'scheduleId','billing','occurrenceAt',floor(extract(epoch from clock_timestamp())*1000)::bigint-1000,'definitionDigest',repeat('9',64),
  'catchupWindowMs',1800000,'roomId','!cron:test')) r;
create temporary table od on commit drop as select pg_temp.occ(jsonb_build_object('operation','dispatch','leaseToken',pg_temp.term()::text,
  'occurrenceId',(select r->>'occurrenceId' from oc))) r;
select atum.cloud_admission_model_reserve((select (r->'budget'->>'reservationId')::uuid from od),'m-occ','default',200);
select atum.cloud_admission_charge((select (r->'budget'->>'reservationId')::uuid from od),'m-occ',120);
select is(pg_temp.avail(),1350::bigint,'the occurrence holds its 600 while it runs');
create temporary table ocd on commit drop as select pg_temp.occ(jsonb_build_object('operation','complete','occurrenceId',(select r->>'occurrenceId' from oc),
  'outcome','failed','usage',jsonb_build_object('computeSeconds',5))) r;
select is((select settled_model_micro_protons||':'||settled_compute_seconds||':'||settled_outcome from atum.cloud_admission_reservations
  where id=(select (r->'budget'->>'reservationId')::uuid from od)),'0:0:failed','a failed occurrence releases its reservation too');
select is(pg_temp.avail()||':'||pg_temp.compute(),'1950:0:108','and the grant is where it was before it');
select is((select r->>'outcome' from ocd),'failed','with the outcome recorded as before');
-- A repeated occurrence completion returns the recorded completion before it reaches the settlement, so its answer
-- cannot disagree with the ledger whatever the repeat says.
select is((select r->>'outcome' from (select pg_temp.occ(jsonb_build_object('operation','complete','occurrenceId',(select r->>'occurrenceId' from oc),
  'outcome','answered','usage',jsonb_build_object('computeSeconds',5))) r) x),'failed','a repeated occurrence completion answers with the outcome that was recorded');
select is(pg_temp.avail()||':'||pg_temp.compute(),'1950:0:108','and moves nothing');

-- ══ Cross-family review (10-17), should-fix: a turn with a PUBLISHED ANSWER is never released as undelivered ═════════
-- failed and uncertain release the reservation because the controller reports that no answer reached the room.  A controller
-- that is wrong must not make a delivered answer free: when the invocation (or occurrence) has a published answer at the time
-- of the settlement, the turn settles on its usage whatever the outcome says.  The proof of delivery is, for the Agent Home flow,
-- a cloud_agent_outbox row of kind 'answer' in state 'published' for the invocation_id / occurrence_id; for the older flow, which
-- writes no outbox row at all, the invocation's own published_event.  A published failure NOTICE (kind 'status') or file is not
-- an answer.  Today's entry points publish only after the completion (`published` needs a completed invocation), so this state
-- is built here directly: the rule is the settlement's own check, not something a controller can trip in the normal order.
create function pg_temp.publish(p_id uuid,p_event text,p_how text,p_occurrence boolean default false) returns void language plpgsql as $$
begin
  if p_how in ('answer','status','file') then
    insert into atum_private.cloud_agent_outbox(outbox_id,owner_principal,agent_principal,invocation_id,occurrence_id,kind,status_code,body_sha256,body_key,
        transaction_id,lease_generation,room_id,event_id,state,published_event,published_at)
      values(gen_random_uuid(),current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,case when not p_occurrence then p_id end,
        case when p_occurrence then p_id end,p_how,case when p_how='status' then 'failed' end,repeat('b',64),'k',gen_random_uuid(),1,'!bill:test',p_event,
        'published','$'||p_event||'-pub',clock_timestamp());
  end if;
  if p_how<>'none' then
    update atum.matrix_invocations set published_event='$'||p_event||'-pub' where fence=p_id;
    update atum_private.cloud_occurrences set published_event='$'||p_event||'-pub' where id=p_id;
  end if;
end $$;
create function pg_temp.turn_pub(p_event text,p_call jsonb,p_outcome text,p_seconds integer,p_how text) returns jsonb language plpgsql as $$
declare c jsonb; d jsonb; v_res uuid; v_inv uuid; v_done jsonb;
begin
  c:=pg_temp.inv('claim',p_event); v_inv:=(c->>'invocationId')::uuid;
  d:=pg_temp.inv('dispatch',p_event,jsonb_build_object('invocationId',v_inv));
  v_res:=(d->'budget'->>'reservationId')::uuid;
  if p_call is not null then
    perform atum.cloud_admission_model_reserve(v_res,'m-'||p_event,'default',(p_call->>'ceiling')::bigint);
    if p_call ? 'charge' then perform atum.cloud_admission_charge(v_res,'m-'||p_event,(p_call->>'charge')::bigint); end if;
  end if;
  perform pg_temp.publish(v_inv,p_event,p_how);
  v_done:=pg_temp.inv('complete',p_event,jsonb_build_object('invocationId',v_inv,'outcome',p_outcome,'usage',jsonb_build_object('computeSeconds',p_seconds)));
  return jsonb_build_object('invocation',v_inv,'reservation',v_res,'done',v_done);
end $$;
create function pg_temp.settled(p_turn jsonb) returns text language sql as $$
  select settled_model_micro_protons||':'||settled_compute_seconds||':'||settled_outcome||':'||state
  from atum.cloud_admission_reservations where id=(p_turn->>'reservation')::uuid
$$;
-- p1: the older flow (no outbox row), published_event on the invocation, reported failed after a billed 250 call and 45 seconds.
create temporary table p1 on commit drop as select pg_temp.turn_pub('$p1','{"ceiling":400,"charge":250}','failed',45,'invocation') r;
select is(pg_temp.settled((select r from p1)),'250:45:failed:settled','a failed turn whose answer was published (the invocation''s published_event) settles on its usage, not at zero');
select is((select r->'done'->>'outcome' from p1),'failed','the outcome it reported is what is recorded and answered (the settlement still carries it)');
select is(pg_temp.err(format($q$select pg_temp.inv('complete','$p1',jsonb_build_object('invocationId',%L,'outcome','failed','usage',jsonb_build_object('computeSeconds',45)))$q$,
  (select r->>'invocation' from p1))),'no error','and the same completion replays');
select is(pg_temp.err(format($q$select pg_temp.inv('complete','$p1',jsonb_build_object('invocationId',%L,'outcome','answered','usage',jsonb_build_object('computeSeconds',45)))$q$,
  (select r->>'invocation' from p1))),'P0001:cloud_request_conflict','another outcome is still a request_conflict');
-- p2: the Agent Home flow, an outbox answer published, reported uncertain with a call that was never billed.
create temporary table p2 on commit drop as select pg_temp.turn_pub('$p2','{"ceiling":300}','uncertain',10,'answer') r;
select is(pg_temp.settled((select r from p2)),'300:10:uncertain:settled','an uncertain turn with a published outbox answer settles on its usage (a call never billed at its maximum)');
select is((select charged_micro_protons from atum.cloud_admission_model_calls where reservation=(select (r->>'reservation')::uuid from p2)),300::bigint,
  'and, being charged, its call row is marked');
-- p3, p4: a published failure notice or file is not an answer: released as the outcome says.
create temporary table p3 on commit drop as select pg_temp.turn_pub('$p3','{"ceiling":400,"charge":200}','failed',20,'status') r;
select is(pg_temp.settled((select r from p3)),'0:0:failed:settled','a published failure NOTICE (outbox kind status) is not an answer: the turn is released');
select is((select charged_micro_protons from atum.cloud_admission_model_calls where reservation=(select (r->>'reservation')::uuid from p3)),200::bigint,
  'and its call row keeps what the gateway recorded');
create temporary table p4 on commit drop as select pg_temp.turn_pub('$p4',null,'uncertain',20,'file') r;
select is(pg_temp.settled((select r from p4)),'0:0:uncertain:settled','nor is a published file');
-- p5: a scheduled occurrence, outbox answer published for its occurrence_id.
create temporary table p5oc on commit drop as select pg_temp.occ(jsonb_build_object('operation','claim','leaseToken',pg_temp.term()::text,
  'scheduleId','pubcase','occurrenceAt',floor(extract(epoch from clock_timestamp())*1000)::bigint-2000,'definitionDigest',repeat('9',64),
  'catchupWindowMs',1800000,'roomId','!cron:test')) r;
create temporary table p5od on commit drop as select pg_temp.occ(jsonb_build_object('operation','dispatch','leaseToken',pg_temp.term()::text,
  'occurrenceId',(select r->>'occurrenceId' from p5oc))) r;
select atum.cloud_admission_model_reserve((select (r->'budget'->>'reservationId')::uuid from p5od),'m-p5','default',200);
select atum.cloud_admission_charge((select (r->'budget'->>'reservationId')::uuid from p5od),'m-p5',120);
select pg_temp.publish((select (r->>'occurrenceId')::uuid from p5oc),'$p5','answer',true);
create temporary table p5done on commit drop as select pg_temp.occ(jsonb_build_object('operation','complete','occurrenceId',(select r->>'occurrenceId' from p5oc),
  'outcome','failed','usage',jsonb_build_object('computeSeconds',5))) r;
select is(pg_temp.settled(jsonb_build_object('reservation',(select r->'budget'->>'reservationId' from p5od))),'120:5:failed:settled',
  'a failed occurrence whose answer was published settles on its usage too');
select is((select r->>'outcome' from p5done),'failed','with the reported outcome recorded');
-- p6 and the monitor: the order today's entry points allow is complete first, publish after.  A turn released as failed that
-- then publishes an answer is the one gap the server cannot close at settlement; the operator query of the runbook finds it.
create temporary table p6 on commit drop as select pg_temp.turn_pub('$p6',null,'failed',7,'none') r;
select is(pg_temp.settled((select r from p6)),'0:0:failed:settled','a failed turn with nothing published is released');
select pg_temp.publish((select (r->>'invocation')::uuid from p6),'$p6','answer');
select is((select string_agg(x.k,',' order by x.k) from (
    select r.idempotency_key k from atum.cloud_admission_reservations r
     where r.state = 'settled' and r.settled_outcome in ('failed', 'uncertain')
       and r.settled_model_micro_protons = 0 and r.settled_compute_seconds = 0
       and atum_private.cloud_answer_published(r.id)
       and r.id in (select (p.r->>'reservation')::uuid from (select r from p1 union all select r from p2 union all select r from p3 union all select r from p4
         union all select r from p6) p)) x),'turn:!bill:test:$p6:'||current_setting('f.agent'),
  'the runbook''s monitor finds exactly the released turn that published an answer afterwards');
select is(pg_temp.avail()||':'||pg_temp.compute(),'1280:0:168','the grant paid only for the turns that used it: 250 + 300 + 120, and 45 + 10 + 5 seconds');
-- The outbox rows above were built only for the settlement checks; the watchdog reads the agent's newest outbox rows as its
-- last activity, so they must not stay behind for the watchdog section.
delete from atum_private.cloud_agent_outbox where agent_principal=current_setting('f.agent')::uuid and room_id='!bill:test';

-- Expiry is unchanged: a reservation that runs out without a completion is charged conservatively.
create temporary table ex1 on commit drop as select atum.cloud_admission_reserve(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  '{"kind":"turn","roomId":"!bill:test","eventId":"$exp"}','turn:expiry-unchanged',600,60) r;
select atum.cloud_admission_model_reserve((select (r->>'reservationId')::uuid from ex1),'m-exp','default',100);
update atum.cloud_admission_reservations set expires_at=clock_timestamp()-interval '1 second' where idempotency_key='turn:expiry-unchanged';
select atum_private.cloud_admission_expire_owner(current_setting('f.owner')::uuid,10);
select is((select settled_model_micro_protons||':'||settled_compute_seconds||':'||coalesce(settled_outcome,'(none)') from atum.cloud_admission_reservations
  where idempotency_key='turn:expiry-unchanged'),'100:60:(none)','expiry still charges the allocated call and the whole compute window, with no outcome');

-- The settle function directly, for every way compute is funded (0234): wallet with credits, paid access.
insert into atum.cloud_trial_offers(version,disclosure_version,enabled,model_alias,model_micro_protons,compute_seconds,concurrent_tasks)
  values(238,1,true,'default',100000,3600,1);
create function pg_temp.second_agent(p_owner uuid,p_request uuid,p_issuer text,p_name text) returns uuid language plpgsql as $$
declare v_begin jsonb;
begin
  v_begin:=atum.matrix_agent_create_begin(p_owner,p_request,p_name);
  return (atum.matrix_agent_create_finish(p_owner,p_request,p_issuer,p_name,'@'||(v_begin->>'username')||':billing.test')->'agent'->>'principal')::uuid;
end $$;
create function pg_temp.funded_owner(p_name text,p_paid boolean,p_credits integer) returns jsonb language plpgsql as $$
declare v_owner uuid; v_agent uuid;
begin
  v_owner:=(atum.matrix_resolve_principal('https://billing.test/',p_name)->>'principal')::uuid;
  v_agent:=atum.matrix_assign_agent(v_owner,'https://billing.test/',p_name||'-x','@'||p_name||'-x:billing.test');
  if p_paid then insert into atum.cloud_paid_access(owner,paid_through) values(v_owner,clock_timestamp()+interval '30 days'); end if;
  perform ledger.grant_promo(v_owner,2000000000,'test-wallet','test-wallet:'||p_name);
  if p_credits is not null then insert into atum.cloud_wallet_compute_credits(owner,available_seconds) values(v_owner,p_credits); end if;
  perform atum.cloud_wallet_funding_set(v_owner,gen_random_uuid(),true);
  return jsonb_build_object('owner',v_owner,'agent',v_agent);
end $$;
create function pg_temp.wallet_turn(p_who jsonb,p_key text,p_outcome text,p_charge bigint) returns jsonb language plpgsql as $$
declare v_res jsonb; v_id uuid;
begin
  v_res:=atum.cloud_admission_reserve((p_who->>'owner')::uuid,(p_who->>'agent')::uuid,
    jsonb_build_object('kind','turn','roomId','!bill:test','eventId','$'||p_key),'turn:'||p_key,600,1800);
  v_id:=(v_res->>'reservationId')::uuid;
  perform atum.cloud_admission_model_reserve(v_id,'m-'||p_key,'default',300);
  perform atum.cloud_admission_charge(v_id,'m-'||p_key,p_charge);
  return atum_private.cloud_admission_settle_outcome(v_id,'complete:'||p_key,
    jsonb_build_array(jsonb_build_object('requestKey','m-'||p_key,'chargedMicroProtons',p_charge)),90,p_outcome);
end $$;
-- Paid access opens the gate (0234); a compute-credits row, when there is one, is what meters the compute.
select set_config('b.credits',pg_temp.funded_owner('credits',true,3600)::text,true);
select set_config('b.paid',pg_temp.funded_owner('paid',true,null)::text,true);
select is(pg_temp.wallet_turn(current_setting('b.credits')::jsonb,'c1','failed',200)->>'chargedMicroProtons','0',
  'a failed turn funded by the wallet and compute credits settles at 0');
select is((ledger._balances((current_setting('b.credits')::jsonb->>'owner')::uuid)->>'available')||':'||(ledger._balances((current_setting('b.credits')::jsonb->>'owner')::uuid)->>'held'),
  '2000000000:0','the wallet is whole again: nothing spent, nothing held');
select is((select held_seconds||':'||used_seconds from atum.cloud_wallet_compute_credits where owner=(current_setting('b.credits')::jsonb->>'owner')::uuid),'0:0',
  'and so are the credit seconds');
select is(pg_temp.wallet_turn(current_setting('b.credits')::jsonb,'c2','answered',200)->>'chargedMicroProtons',(200+ledger._usage_price(90,(select r from ledger.usage_rates r where revision='cloud_compute@20261102.1')))::text,'the same wallet charges an answered turn');
select is((select held_seconds||':'||used_seconds from atum.cloud_wallet_compute_credits where owner=(current_setting('b.credits')::jsonb->>'owner')::uuid),'0:0',
  'retired credit seconds remain untouched');
select is(pg_temp.wallet_turn(current_setting('b.credits')::jsonb,'c3','stopped',120)->>'chargedMicroProtons',(120+ledger._usage_price(90,(select r from ledger.usage_rates r where revision='cloud_compute@20261102.1')))::text,
  'a stopped turn funded by the wallet is charged what it used (review fix 7), not released');
select is((ledger._balances((current_setting('b.credits')::jsonb->>'owner')::uuid)->>'available')||':'||(select held_seconds||':'||used_seconds from atum.cloud_wallet_compute_credits where owner=(current_setting('b.credits')::jsonb->>'owner')::uuid),
  (2000000000-320-2*ledger._usage_price(90,(select r from ledger.usage_rates r where revision='cloud_compute@20261102.1')))::text||':0:0','the wallet paid 200 and 120, and the credit seconds used are the measured 90 of each of the two turns');
select is(pg_temp.wallet_turn(current_setting('b.paid')::jsonb,'p1','uncertain',150)->>'chargedMicroProtons','0',
  'an uncertain turn funded by paid access settles at 0');
select is((ledger._balances((current_setting('b.paid')::jsonb->>'owner')::uuid)->>'available')||':'||(select settled_compute_seconds from atum.cloud_admission_reservations where idempotency_key='turn:p1'),
  '2000000000:0','the wallet is whole and no compute seconds are recorded as used');
select is(pg_temp.err($$select atum_private.cloud_admission_settle_outcome(gen_random_uuid(),'k','[]',1,'bogus')$$),'P0001:cloud_invalid',
  'an outcome outside the closed list is refused');

-- ══ (a) Hysteresis: a destination must be eligible continuously before it outranks a healthy holder ═══
-- Two Macs, ranked ahead of the cloud (A) and behind it (B).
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
select set_config('p.a','22222222-2222-4222-8222-222222222222',true);
select set_config('p.b','33333333-3333-4333-8333-333333333333',true);
create temporary table saved on commit drop as select pg_temp.policy('23800000-0000-4000-8000-000000000001',0,
  '["mac:22222222-2222-4222-8222-222222222222","cloud","mac:33333333-3333-4333-8333-333333333333"]','[]') r;
select is((select r->>'revision' from saved),'1','a policy is saved: Mac A first, then the cloud, then Mac B');
select set_config('p.local_a','23800000-0000-4000-8000-00000000000a',true);
select set_config('p.local_b','23800000-0000-4000-8000-00000000000b',true);
create temporary table local_begun on commit drop as
  select id,atum.matrix_local_executor_begin(current_setting('f.owner')::uuid,id,'enroll',current_setting('f.agent')::uuid,host) r
  from (values(current_setting('p.local_a')::uuid,'MAC-A'),(current_setting('p.local_b')::uuid,'MAC-B')) x(id,host);
select atum.matrix_executor_finish(current_setting('f.owner')::uuid,id,(r->>'operationId')::uuid,
  'Dwell'||right(id::text,1),clock_timestamp()+interval '30 minutes') from local_begun;
create function pg_temp.mac_a_streak_start(p_ago interval) returns void language sql as $$
  update atum_private.matrix_lease_attempts set eligible_since=clock_timestamp()-p_ago where executor=current_setting('p.local_a')::uuid
$$;

-- 1. A Mac that has only just woken does not take the agent from the cloud holder that is serving it.
select pg_temp.cloud_acquire(pg_temp.term()::text);
create temporary table a_first on commit drop as select pg_temp.local_acquire(current_setting('p.local_a')::uuid) r;
select is((select r->>'held' from a_first),'false','the cloud holds the agent; Mac A, ranked first, is told to wait');
create temporary table c_renew1 on commit drop as select pg_temp.cloud_acquire(pg_temp.term()::text) r;
select is((select r->>'held'||':'||(r->'selection'->>'yield') from c_renew1),'true:false',
  'a healthy idle holder is NOT told to yield to a candidate that has been eligible for seconds');
select is(pg_temp.status()->>'desired','cloud','status keeps the holder as the desired destination');
select is(pg_temp.status()->>'state','working','and reports the agent working, not yielding');
select is(pg_temp.status()->'destinations'->'mac:22222222-2222-4222-8222-222222222222'->>'state','ready','the Mac is shown ready: it is eligible, it simply has not outranked the holder yet');
-- Cross-family review (10-17), nit: the count of eligible Macs and the Mac rows come from ONE read of the Macs.  Two reads
-- (the old cursor was opened twice) could disagree by a lease attempt that committed in between.  A transaction's own scan
-- counters show how many times the inventory read the device services.
create function pg_temp.ds_scans() returns bigint language sql as $$
  select coalesce((select seq_scan+coalesce(idx_scan,0) from pg_stat_xact_user_tables where relid='atum_private.device_services'::regclass),0)::bigint
$$;
select set_config('ds.mark',pg_temp.ds_scans()::text,true);
select count(*) from atum_private.matrix_execution_inventory(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid);
select is(pg_temp.ds_scans()-current_setting('ds.mark')::bigint,1::bigint,'one inventory call reads the owner''s Macs once, so the eligible-Mac count and the Mac rows cannot disagree');

-- 2. A busy holder is never preempted, however long the candidate has been waiting.
select pg_temp.mac_a_streak_start(interval '6 minutes');
insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,fence,state,expires_at,lease_token)
  select '!dwell:test','$busy',current_setting('f.agent')::uuid,current_setting('f.owner')::uuid,current_setting('f.executor')::uuid,repeat('9',64),
    'OWNER',x.device,gen_random_uuid(),'claimed',clock_timestamp()+interval '1 minute',pg_temp.term()
  from atum.matrix_executors x where x.id=current_setting('f.executor')::uuid;
select pg_temp.local_acquire(current_setting('p.local_a')::uuid);
select is((select (pg_temp.cloud_acquire(pg_temp.term()::text)->'selection'->>'yield')),'false','a busy holder keeps its term against a candidate that has dwelled');
select is(pg_temp.status()->>'desired','cloud','status keeps the busy holder desired');
delete from atum.matrix_invocations where agent=current_setting('f.agent')::uuid and room='!dwell:test';

-- 3. After the dwell time the idle holder yields and the candidate takes the term.
select pg_temp.local_acquire(current_setting('p.local_a')::uuid);
create temporary table c_renew2 on commit drop as select pg_temp.cloud_acquire(pg_temp.term()::text) r;
select is((select r->'selection'->>'yield'||':'||(r->'selection'->>'reason') from c_renew2),'true:higher_priority',
  'once the candidate has been eligible for the dwell time the idle holder is told to yield');
select is(pg_temp.status()->>'state'||':'||(pg_temp.status()->>'desired'),'yielding:mac:22222222-2222-4222-8222-222222222222','status shows the handover');
select pg_temp.cloud_release();
create temporary table a_takes on commit drop as select pg_temp.local_acquire(current_setting('p.local_a')::uuid) r;
select is((select r->>'held' from a_takes),'true','Mac A takes the agent after the release');

-- 4. The streak is kept by a trigger on the attempt row: consecutive attempts within the 60 s window continue it, a gap restarts it.
create temporary table streak on commit drop as select clock_timestamp() t0;
delete from atum_private.matrix_lease_attempts where executor=current_setting('p.local_b')::uuid;
insert into atum_private.matrix_lease_attempts(executor,owner,agent,attempted_at,readiness)
  values(current_setting('p.local_b')::uuid,current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,(select t0 from streak)-interval '10 minutes',null);
create function pg_temp.b_since() returns interval language sql as $$
  select (select t0 from streak)-eligible_since from atum_private.matrix_lease_attempts where executor=current_setting('p.local_b')::uuid
$$;
select is(pg_temp.b_since(),interval '10 minutes','the first attempt starts the streak');
update atum_private.matrix_lease_attempts set attempted_at=(select t0 from streak)-interval '10 minutes'+interval '40 seconds' where executor=current_setting('p.local_b')::uuid;
select is(pg_temp.b_since(),interval '10 minutes','an attempt 40 s later continues it');
update atum_private.matrix_lease_attempts set attempted_at=(select t0 from streak)-interval '10 minutes'+interval '100 seconds' where executor=current_setting('p.local_b')::uuid;
select is(pg_temp.b_since(),interval '10 minutes','another 60 s later still continues it (the window is inclusive)');
update atum_private.matrix_lease_attempts set attempted_at=(select t0 from streak)-interval '10 minutes'+interval '200 seconds' where executor=current_setting('p.local_b')::uuid;
select is(pg_temp.b_since(),interval '10 minutes' - interval '200 seconds','a gap of 100 s restarts the streak at that attempt');
update atum_private.matrix_lease_attempts set attempted_at=(select t0 from streak)-interval '30 minutes' where executor=current_setting('p.local_b')::uuid;
select is(pg_temp.b_since(),interval '30 minutes','an attempt that goes back in time restarts it too');
update atum_private.matrix_lease_attempts set readiness='{"x":1}' where executor=current_setting('p.local_b')::uuid;
select is(pg_temp.b_since(),interval '30 minutes','an update that is not a new attempt leaves it alone');
select ok(not atum_private.matrix_execution_dwelled(current_setting('p.local_b')::uuid,clock_timestamp()),'a long streak that ended long ago has not dwelled: the attempt must be recent');
update atum_private.matrix_lease_attempts set attempted_at=clock_timestamp() where executor=current_setting('p.local_b')::uuid;
update atum_private.matrix_lease_attempts set eligible_since=clock_timestamp()-interval '6 minutes' where executor=current_setting('p.local_b')::uuid;
select ok(atum_private.matrix_execution_dwelled(current_setting('p.local_b')::uuid,clock_timestamp()),'a recent attempt on a six-minute streak has dwelled');
update atum_private.matrix_lease_attempts set eligible_since=clock_timestamp()-interval '4 minutes' where executor=current_setting('p.local_b')::uuid;
select ok(not atum_private.matrix_execution_dwelled(current_setting('p.local_b')::uuid,clock_timestamp()),'and one on a four-minute streak has not');
update atum_private.matrix_lease_attempts set eligible_since=null where executor=current_setting('p.local_b')::uuid;
select ok(not atum_private.matrix_execution_dwelled(current_setting('p.local_b')::uuid,clock_timestamp()),'an attempt that found its destination ineligible has no streak, so it has not dwelled');
update atum_private.matrix_failover_policy set dwell_minutes=0 where singleton;
select ok(atum_private.matrix_execution_dwelled(current_setting('p.local_b')::uuid,clock_timestamp()),'unless the dwell is switched off (dwell_minutes = 0): a fresh attempt is enough');
update atum_private.matrix_failover_policy set dwell_minutes=5 where singleton;

-- 5. With no healthy holder nothing waits: the first eligible destination takes the agent on its first attempt.
delete from atum_private.matrix_executor_leases where agent=current_setting('f.agent')::uuid;
update atum_private.matrix_lease_attempts set attempted_at=clock_timestamp()-interval '3 minutes',eligible_since=clock_timestamp()-interval '3 minutes'
  where executor<>current_setting('p.local_b')::uuid and agent=current_setting('f.agent')::uuid;
delete from atum_private.matrix_lease_attempts where executor=current_setting('p.local_b')::uuid;
create temporary table b_cold on commit drop as select pg_temp.local_acquire(current_setting('p.local_b')::uuid) r;
select is((select r->>'held' from b_cold),'true','a Mac that wakes to an agent nobody serves takes it on its first attempt');

-- 6. dwell_minutes = 0 is the old behaviour without a rollback.
update atum_private.matrix_failover_policy set dwell_minutes=0 where singleton;
select pg_temp.local_acquire(current_setting('p.local_a')::uuid);
select is(pg_temp.status()->>'desired','mac:22222222-2222-4222-8222-222222222222','with the dwell switched off the first-ranked eligible destination is desired at once');
update atum_private.matrix_failover_policy set dwell_minutes=5 where singleton;

-- An idle holder is not made busy by a turn that ended without anything to publish (the inventory used to call a
-- completed, unpublished turn busy whatever its outcome, so after a failed turn the first-ranked cloud holder was
-- not desired and was told to yield to a lower-ranked Mac).
create function pg_temp.cloud_activity() returns text language sql as $$
  select i.activity from atum_private.matrix_execution_inventory(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid) i where i.destination='cloud'
$$;
-- 0243: a turn stamped with a lease term is activity only while that term is live (an executor without one reads idle however many
-- unexpired stamped turns it has), so the cloud executor is made the holder again, under the term the fixture's turn ran under, for these
-- two checks.
delete from atum_private.matrix_executor_leases where agent=current_setting('f.agent')::uuid;
insert into atum_private.matrix_executor_leases(agent,owner,executor,device,acquired_at,expires_at,token)
  select i.agent,i.owner,i.executor,i.agent_device,clock_timestamp(),clock_timestamp()+interval '60 seconds',i.lease_token
  from atum.matrix_invocations i where i.fence=current_setting('f.invocation')::uuid;
select is(pg_temp.cloud_activity(),'idle','failed, stopped and uncertain turns that were never published do not make the cloud destination busy');
update atum.matrix_invocations set published_event=null where fence=current_setting('f.invocation')::uuid;
select is(pg_temp.cloud_activity(),'working','but an answered turn whose answer is not published yet does: its holder is working');
update atum.matrix_invocations set published_event='$t1-published' where fence=current_setting('f.invocation')::uuid;

-- ══ (b) answering_mode follows the policy; a real off switch ══════════════════════════════════════
create function pg_temp.reset_state() returns void language sql as $$
  delete from atum_private.matrix_executor_leases where agent=current_setting('f.agent')::uuid;
  delete from atum_private.cloud_file_lease_attestations where agent=current_setting('f.agent')::uuid;
  delete from atum_private.matrix_lease_attempts where agent=current_setting('f.agent')::uuid;
  delete from atum_private.matrix_watchdog_holds where agent=current_setting('f.agent')::uuid;
$$;
create function pg_temp.busy_cloud(p_event text) returns void language sql as $$
  insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,fence,state,expires_at,lease_token)
    select '!mode:test',p_event,current_setting('f.agent')::uuid,current_setting('f.owner')::uuid,current_setting('f.executor')::uuid,repeat('9',64),
      'OWNER',x.device,gen_random_uuid(),'claimed',clock_timestamp()+interval '1 minute',pg_temp.term()
    from atum.matrix_executors x where x.id=current_setting('f.executor')::uuid
$$;
create function pg_temp.idle_cloud() returns void language sql as $$
  delete from atum.matrix_invocations where agent=current_setting('f.agent')::uuid and room='!mode:test'
$$;
select pg_temp.reset_state();
select is(pg_temp.mode(),'cloud','with the cloud destination enabled the compatibility field is cloud');
create temporary table cloud_off on commit drop as select pg_temp.policy('23800000-0000-4000-8000-000000000002',1,
  '["mac:22222222-2222-4222-8222-222222222222","cloud","mac:33333333-3333-4333-8333-333333333333"]','["cloud"]') r;
select is(pg_temp.mode(),'local','turning the cloud destination off makes the agent a local one: the field follows the policy');
select is((select count(*)::integer from atum_private.matrix_answering_changes where agent=current_setting('f.agent')::uuid and to_mode='local'),1,
  'and the change is recorded in the answering audit');
create temporary table cloud_on on commit drop as select pg_temp.policy('23800000-0000-4000-8000-000000000003',2,
  '["mac:22222222-2222-4222-8222-222222222222","cloud","mac:33333333-3333-4333-8333-333333333333"]','[]') r;
select is(pg_temp.mode(),'cloud','turning it on again reopens the cloud entry points');
-- A cloud turn in flight keeps them open; the lease gate finishes the flip once it is over.
select pg_temp.cloud_acquire();
select pg_temp.busy_cloud('$mode');
create temporary table cloud_off_busy on commit drop as select pg_temp.policy('23800000-0000-4000-8000-000000000004',3,
  '["mac:22222222-2222-4222-8222-222222222222","cloud","mac:33333333-3333-4333-8333-333333333333"]','["cloud"]') r;
select is((select r->>'revision' from cloud_off_busy),'4','the policy write is accepted while the cloud holder is busy');
select is(pg_temp.mode(),'cloud','but the field stays cloud until the busy cloud turn is over');
select pg_temp.idle_cloud();
select pg_temp.local_acquire(current_setting('p.local_a')::uuid);
select is(pg_temp.mode(),'local','and the next lease attempt completes the flip');
select is((select count(*)::integer from atum_private.matrix_answering_changes where agent=current_setting('f.agent')::uuid),4,
  'with one audit row per actual change: the fixture''s switch to cloud, then local, cloud and local again (the busy write adds none)');

-- The off switch.
create function pg_temp.off(p_request uuid,p_revision bigint) returns jsonb language sql as $$
  select atum.matrix_execution_policy_off(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
    jsonb_build_object('requestId',p_request,'expectedRevision',p_revision))
$$;
select is(pg_temp.off('23800000-0000-4000-8000-000000000010',1)->'_executionPolicyError'->>'reason','revision_conflict','the off switch is fenced by revision');
select is((pg_temp.off('23800000-0000-4000-8000-000000000011',1)->'_executionPolicyError'->>'revision')::integer,4,'and says what the current revision is');
select is(pg_temp.err(format($q$select atum.matrix_execution_policy_off(%L,%L,'{"requestId":"23800000-0000-4000-8000-000000000012","expectedRevision":4,"extra":1}'::jsonb)$q$,
  current_setting('f.owner'),current_setting('f.agent'))),'P0001:matrix_invalid:invalid','its input is exactly a request ID and a revision');
select is(pg_temp.err(format('select atum.matrix_execution_policy_off(%L,%L,%L::jsonb)',gen_random_uuid(),current_setting('f.agent'),
  '{"requestId":"23800000-0000-4000-8000-000000000013","expectedRevision":0}')),'P0001:matrix_denied','another owner cannot turn it off');
select is(pg_temp.err(format('select atum.matrix_execution_policy_off(%L,%L,%L::jsonb)',current_setting('f.owner'),gen_random_uuid(),
  '{"requestId":"23800000-0000-4000-8000-000000000014","expectedRevision":0}')),'P0001:matrix_not_found','and an unknown agent is not found');
-- A cloud turn in flight: the same refusal as the legacy cloud-to-local switch.
select pg_temp.busy_cloud('$off');
select is(pg_temp.err(format('select atum.matrix_execution_policy_off(%L,%L,%L::jsonb)',current_setting('f.owner'),current_setting('f.agent'),
  '{"requestId":"23800000-0000-4000-8000-000000000015","expectedRevision":4}')),'PT409:matrix_conflict:queue_busy','it refuses while a cloud turn is in flight');
select is((select count(*)::integer from atum_private.matrix_execution_policies where agent=current_setting('f.agent')::uuid),1,'and nothing changed');
select pg_temp.idle_cloud();
-- Off, called the way production calls it.
set local role service_role;
select atum.matrix_execution_policy_off(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  '{"requestId":"23800000-0000-4000-8000-000000000016","expectedRevision":4}'::jsonb)::text as off_result \gset
reset role;
select is((:'off_result'::jsonb)->>'source'||':'||((:'off_result'::jsonb)->>'revision'),'default:0','the agent is back on the default, unsaved resolution (revision 0)');
select is((select count(*)::integer from atum_private.matrix_execution_policies where agent=current_setting('f.agent')::uuid),0,'the saved policy is gone');
select is((select count(*)::integer from atum_private.matrix_executor_leases where agent=current_setting('f.agent')::uuid and executor=current_setting('f.executor')::uuid),0,
  'the idle cloud term is gone with it');
select is((select count(*)::integer from atum.matrix_executors where id in (current_setting('p.local_a')::uuid,current_setting('p.local_b')::uuid) and state='active'),2,
  'and no Mac executor was revoked');
select is(pg_temp.mode(),'local','the agent answers locally again');
select is(atum.matrix_execution_policy_off(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  '{"requestId":"23800000-0000-4000-8000-000000000016","expectedRevision":4}'::jsonb),(:'off_result')::jsonb,'an exact replay returns the accepted result');
select is(pg_temp.off('23800000-0000-4000-8000-000000000016',0)->'_executionPolicyError'->>'reason','request_conflict','one request ID cannot name another body');
select is(pg_temp.off('23800000-0000-4000-8000-000000000017',0)->>'source','default','turning off an agent that has no policy is a no-op, not an error');
select is(pg_temp.err(format($q$select atum.matrix_agent_set_answering_mode(%L,%L,'local','local')$q$,current_setting('f.owner'),current_setting('f.agent'))),'no error',
  'the legacy switch accepts the agent again: there is one writer at a time, and now it is the legacy one');
select is(pg_temp.cloud_acquire()->>'reason','local_answering','the cloud executor is refused by the legacy path, as for any local agent');
create temporary table legacy_mac on commit drop as select pg_temp.local_acquire(current_setting('p.local_a')::uuid) r;
select is((select r->>'held' from legacy_mac),'true','and a Mac leases through the legacy path without a saved policy');
select ok((select (r->'selection'->>'generation')::bigint>0 and r->'selection'->>'yield'='false' from legacy_mac),
  'which carries the agent''s lease generation, not a saved policy (0284)');
create temporary table policy_again on commit drop as select pg_temp.policy('23800000-0000-4000-8000-000000000018',0,
  '["cloud","mac:22222222-2222-4222-8222-222222222222","mac:33333333-3333-4333-8333-333333333333"]','[]') r;
select is((select r->>'source'||':'||(r->>'revision') from policy_again),'saved:1','a new policy can be saved after the off switch, from revision 0');
select is(pg_temp.mode(),'cloud','and cloud being enabled makes the field cloud again');

-- ══ Every replaced entry point, called the way production calls it: as service_role ══════════════════
-- The replaced bodies call the new private helpers as their definer; none of it may depend on the caller's privileges.
-- The billing turns above used up the grant's 120 compute seconds; later sections need room for more turns.
update ledger.cloud_trial_grants set compute_total=100000 where owner=current_setting('f.owner')::uuid;
select pg_temp.reset_state();
select pg_temp.cloud_acquire() ->> 'held' as acquired \gset
select pg_temp.term()::text as tok \gset
set local role service_role;
select atum.matrix_execution_status(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid)->>'state' as r_status \gset
select atum.matrix_execution_policy_read(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid)->>'source' as r_read \gset
select atum.matrix_execution_policy_write(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,jsonb_build_object(
  'requestId','23800000-0000-4000-8000-000000000040','expectedRevision',1,
  'order','["cloud","mac:22222222-2222-4222-8222-222222222222","mac:33333333-3333-4333-8333-333333333333"]'::jsonb,'disabled','[]'::jsonb))->>'revision' as r_write \gset
select atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',jsonb_build_object('operation','acquire','executorId',current_setting('f.executor'),
  'protocol',3,'leaseToken',:'tok','readiness',jsonb_build_object('runtimeRevision','64d4840438','capabilities','["browser","files","models","shell"]'::jsonb,
  'definitionRevision',7)))->>'held' as r_cloud \gset
select atum.matrix_executor_lease(current_setting('f.owner')::uuid,jsonb_build_object('operation','acquire','executorId',current_setting('p.local_a'),
  'protocol',2))->>'held' as r_mac \gset
select atum.cloud_controller_invocation('16100000-0000-4000-8000-000000000001',jsonb_build_object('operation','claim','executorId',current_setting('f.executor'),
  'roomId','!svc:test','eventId','$svc','requestHash',repeat('a',64),'senderDevice','OWNER','protocol',3,'admission','automatic','leaseToken',:'tok'))->>'invocationId' as r_inv \gset
select atum.cloud_controller_invocation('16100000-0000-4000-8000-000000000001',jsonb_build_object('operation','dispatch','executorId',current_setting('f.executor'),
  'roomId','!svc:test','eventId','$svc','requestHash',repeat('a',64),'senderDevice','OWNER','protocol',3,'admission','automatic','leaseToken',:'tok',
  'invocationId',:'r_inv'))->'budget'->>'reservationId' as r_res \gset
select atum.cloud_controller_invocation('16100000-0000-4000-8000-000000000001',jsonb_build_object('operation','complete','executorId',current_setting('f.executor'),
  'roomId','!svc:test','eventId','$svc','requestHash',repeat('a',64),'senderDevice','OWNER','protocol',3,'admission','automatic','leaseToken',:'tok',
  'invocationId',:'r_inv','outcome','uncertain','usage',jsonb_build_object('computeSeconds',2)))->>'outcome' as r_out \gset
select atum.cloud_controller_occurrence('16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,jsonb_build_object(
  'executorId',current_setting('f.executor'),'protocol',3,'operation','claim','leaseToken',:'tok','scheduleId','svc','occurrenceAt',
  floor(extract(epoch from clock_timestamp())*1000)::bigint-1000,'definitionDigest',repeat('9',64),'catchupWindowMs',1800000,'roomId','!cron:svc'))->>'occurrenceId' as r_occ \gset
select atum.cloud_controller_occurrence('16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,jsonb_build_object(
  'executorId',current_setting('f.executor'),'protocol',3,'operation','dispatch','leaseToken',:'tok','occurrenceId',:'r_occ'))->'budget'->>'reservationId' as r_occ_res \gset
select atum.cloud_controller_occurrence('16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,jsonb_build_object(
  'executorId',current_setting('f.executor'),'protocol',3,'operation','complete','occurrenceId',:'r_occ','outcome','failed',
  'usage',jsonb_build_object('computeSeconds',4)))->>'outcome' as r_occ_out \gset
reset role;
select is(:'r_status'||':'||:'r_read'||':'||:'r_write','working:saved:2','status, policy read and policy write run as service_role');
select is(:'acquired'||':'||:'r_cloud'||':'||:'r_mac','true:true:false','the cloud lease renews and the Mac waits, as service_role');
select is(:'r_out'||':'||:'r_occ_out','uncertain:failed','a turn and an occurrence complete as service_role with their outcomes');
select is((select string_agg(settled_model_micro_protons||'/'||settled_compute_seconds||'/'||settled_outcome,',' order by settled_outcome) from atum.cloud_admission_reservations
  where id in (:'r_res'::uuid,:'r_occ_res'::uuid)),'0/0/failed,0/0/uncertain','and both are released');
-- The published-answer rule, called as service_role (the settlement and the helper it asks run as their definer, whatever the caller may read):
-- claim and dispatch as service_role; the call and the published answer are set up as the superuser (the gateway and the publisher are
-- not service_role); the completion reports `failed` as service_role.
set local role service_role;
select atum.cloud_controller_invocation('16100000-0000-4000-8000-000000000001',jsonb_build_object('operation','claim','executorId',current_setting('f.executor'),
  'roomId','!svc:test','eventId','$svc2','requestHash',repeat('a',64),'senderDevice','OWNER','protocol',3,'admission','automatic','leaseToken',:'tok'))->>'invocationId' as s2_inv \gset
select atum.cloud_controller_invocation('16100000-0000-4000-8000-000000000001',jsonb_build_object('operation','dispatch','executorId',current_setting('f.executor'),
  'roomId','!svc:test','eventId','$svc2','requestHash',repeat('a',64),'senderDevice','OWNER','protocol',3,'admission','automatic','leaseToken',:'tok',
  'invocationId',:'s2_inv'))->'budget'->>'reservationId' as s2_res \gset
reset role;
select atum.cloud_admission_model_reserve(:'s2_res'::uuid,'m-svc2','default',50);
select pg_temp.publish(:'s2_inv'::uuid,'$svc2','answer');
set local role service_role;
select atum.cloud_controller_invocation('16100000-0000-4000-8000-000000000001',jsonb_build_object('operation','complete','executorId',current_setting('f.executor'),
  'roomId','!svc:test','eventId','$svc2','requestHash',repeat('a',64),'senderDevice','OWNER','protocol',3,'admission','automatic','leaseToken',:'tok',
  'invocationId',:'s2_inv','outcome','failed','usage',jsonb_build_object('computeSeconds',0)))->>'outcome' as s2_out \gset
reset role;
select is(:'s2_out'||':'||(select settled_model_micro_protons||':'||settled_compute_seconds||':'||settled_outcome from atum.cloud_admission_reservations where id=:'s2_res'::uuid),
  'failed:50:0:failed','a failed completion that follows a published answer settles on its usage when called as service_role');
select is(has_function_privilege('service_role','atum_private.cloud_answer_published(uuid)','EXECUTE'),false,'although service_role cannot call the helper itself');
delete from atum_private.cloud_agent_outbox where agent_principal=current_setting('f.agent')::uuid and room_id='!bill:test';

-- ══ (b) Review fix 3: only a LIVE cloud term's turn is in flight ═══════════════════════════════════
-- A 'taken' queue row left by a term that is gone (a watchdog stop, a lost lease, a crash) cannot be committed by
-- anyone; it must not freeze answering_mode at 'cloud' or make the off switch return queue_busy.
create function pg_temp.taken_row(p_event text,p_hash text) returns void language sql as $$
  insert into atum_private.cloud_agent_queue(owner_principal,agent_principal,source,room_id,event_id,request_hash,origin_kind,sender_device,
      enqueued_at,state,taken_lease_generation,taken_lease_token_hash,taken_at)
    values(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'matrix','!stale:test',p_event,repeat('a',64),'other','OWNER',
      clock_timestamp()-interval '10 minutes','taken',1,p_hash,clock_timestamp()-interval '9 minutes')
$$;
create function pg_temp.drop_taken() returns void language sql as $$
  delete from atum_private.cloud_agent_queue where agent_principal=current_setting('f.agent')::uuid and room_id='!stale:test'
$$;
create function pg_temp.policy_now_revision() returns bigint language sql as $$
  select coalesce((select revision from atum_private.matrix_execution_policies where agent=current_setting('f.agent')::uuid),0)
$$;
create function pg_temp.sync_order() returns jsonb language sql as $$
  select '["cloud","mac:22222222-2222-4222-8222-222222222222","mac:33333333-3333-4333-8333-333333333333"]'::jsonb
$$;
select pg_temp.reset_state();
select pg_temp.taken_row('$stale1',repeat('a',43));
select ok(not atum_private.matrix_cloud_turn_in_flight(current_setting('f.agent')::uuid,clock_timestamp()),'a taken row with no live cloud term is not a turn in flight');
select pg_temp.policy_next('23800000-0000-4000-8000-000000000060',pg_temp.sync_order(),'["cloud"]');
select is(pg_temp.mode(),'local','the policy turns cloud off and answering_mode follows it, although a stale taken row is left in the queue');
select pg_temp.policy_next('23800000-0000-4000-8000-000000000061',pg_temp.sync_order(),'[]');
select is(pg_temp.mode(),'cloud','and turning cloud back on reopens it');
create temporary table stale_off on commit drop as select pg_temp.off('23800000-0000-4000-8000-000000000062',pg_temp.policy_now_revision()) r;
select is((select r->>'source' from stale_off),'default','the off switch is not refused by the stale row either');
select is(pg_temp.mode(),'local','and the agent answers locally again');
select is((select state from atum_private.cloud_agent_queue where agent_principal=current_setting('f.agent')::uuid and event_id='$stale1'),'taken',
  'the stale row itself is left alone: the controller abandons it through the stale list if cloud ever takes the agent again');
select pg_temp.drop_taken();
-- Under a live term it still counts.
select pg_temp.policy_next('23800000-0000-4000-8000-000000000063',pg_temp.sync_order(),'[]');
select pg_temp.reset_state();
select pg_temp.cloud_acquire();
select pg_temp.taken_row('$live1',atum_private.lease_token_hash(pg_temp.term()::text));
select ok(atum_private.matrix_cloud_turn_in_flight(current_setting('f.agent')::uuid,clock_timestamp()),'a message taken under the live cloud term is a turn in flight');
select pg_temp.policy_next('23800000-0000-4000-8000-000000000064',pg_temp.sync_order(),'["cloud"]');
select is(pg_temp.mode(),'cloud','so the policy write waits: the field stays cloud');
select is(pg_temp.err(format('select atum.matrix_execution_policy_off(%L,%L,%L::jsonb)',current_setting('f.owner'),current_setting('f.agent'),
  jsonb_build_object('requestId','23800000-0000-4000-8000-000000000065','expectedRevision',pg_temp.policy_now_revision())::text)),
  'PT409:matrix_conflict:queue_busy','and the off switch refuses while the live term has a taken message');
select pg_temp.drop_taken();
select pg_temp.local_acquire(current_setting('p.local_a')::uuid);
select is(pg_temp.mode(),'local','once it is gone the next lease attempt completes the flip');
select pg_temp.policy_next('23800000-0000-4000-8000-000000000066',pg_temp.sync_order(),'[]');
select is(pg_temp.mode(),'cloud','and the policy is back to cloud first and enabled for what follows');

-- ══ (e) The watchdog ══════════════════════════════════════════════════════════════════════════════
create function pg_temp.fresh_a() returns void language sql as $$
  -- Mac A's lease attempts: a fresh one, so it is eligible and idle (the next destination).
  select pg_temp.local_acquire(current_setting('p.local_a')::uuid)
$$;
create function pg_temp.queue(p_state text,p_event text,p_age interval) returns void language sql as $$
  insert into atum_private.cloud_agent_queue(owner_principal,agent_principal,source,room_id,event_id,request_hash,origin_kind,sender_device,
      enqueued_at,state,taken_lease_generation,taken_lease_token_hash,taken_at)
    values(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'matrix','!wd:test',p_event,repeat('a',64),'other','OWNER',
      clock_timestamp()-p_age-interval '1 second',p_state,
      case when p_state='taken' then 1 end,case when p_state='taken' then repeat('a',43) end,case when p_state='taken' then clock_timestamp()-p_age end)
$$;
create function pg_temp.old_term(p_age interval) returns void language sql as $$
  update atum_private.matrix_executor_leases set acquired_at=clock_timestamp()-p_age where agent=current_setting('f.agent')::uuid
$$;
create function pg_temp.events() returns integer language sql as $$
  select count(*)::integer from atum_private.matrix_watchdog_events where agent=current_setting('f.agent')::uuid
$$;
create function pg_temp.holds() returns integer language sql as $$
  select count(*)::integer from atum_private.matrix_watchdog_holds where agent=current_setting('f.agent')::uuid and held_until>clock_timestamp()
$$;
create function pg_temp.cloud_lease() returns integer language sql as $$
  select count(*)::integer from atum_private.matrix_executor_leases where agent=current_setting('f.agent')::uuid and executor=current_setting('f.executor')::uuid
$$;
create function pg_temp.wd_reset() returns void language plpgsql as $$
begin
  perform pg_temp.reset_state();
  delete from atum_private.cloud_agent_outbox where agent_principal=current_setting('f.agent')::uuid and room_id='!wd:test';
  delete from atum_private.cloud_agent_queue where agent_principal=current_setting('f.agent')::uuid;
  delete from atum_private.cloud_invocation_outcomes where invocation in (select fence from atum.matrix_invocations
    where agent=current_setting('f.agent')::uuid and room in ('!mode:test','!wd:test'));
  delete from atum.matrix_invocations where agent=current_setting('f.agent')::uuid and room in ('!mode:test','!wd:test');
end $$;
-- The cloud holds a settled term; Mac A is fresh. Called with the term's age.
create function pg_temp.cloud_holds(p_age interval) returns void language plpgsql as $$
begin
  perform pg_temp.wd_reset();
  perform pg_temp.cloud_acquire();
  perform pg_temp.old_term(p_age);
  perform pg_temp.fresh_a();
end $$;

-- Off by default.
update atum_private.matrix_failover_policy set watchdog_enabled=false where singleton;
select pg_temp.cloud_holds(interval '10 minutes');
select pg_temp.queue('queued','$wd1',interval '4 minutes');
select is(atum.cloud_watchdog_run()->>'enabled','false','the watchdog does nothing until it is switched on');
select is(pg_temp.cloud_lease(),1,'and the cloud term is untouched');
-- A dry run reports and changes nothing.
create temporary table dry on commit drop as select atum.cloud_watchdog_run(true) r;
select is((select r->>'wouldStop'||':'||(r->>'stopped') from dry),'1:0','a dry run says it would stop the one stalled holder');
select is((select r->'decisions'->0->>'reason'||':'||(r->'decisions'->0->>'destination') from dry),'queued_untaken:cloud',
  'naming the closed reason and the logical destination');
select is(pg_temp.cloud_lease()||':'||pg_temp.holds()||':'||pg_temp.events(),'1:0:0','and nothing is stopped, held or recorded');
-- Cross-family review (10-17), should-fix: "changes nothing" includes the retention deletes.  An expired hold and a 31-day-old
-- event exist; a dry run leaves both, a real run (below) removes them.
insert into atum_private.matrix_watchdog_holds(agent,destination,held_until,reason)
  values(current_setting('f.agent')::uuid,'mac:33333333-3333-4333-8333-333333333333',clock_timestamp()-interval '2 days','queued_untaken');
insert into atum_private.matrix_watchdog_events(at,owner,agent,destination,reason,waiting_seconds)
  values(clock_timestamp()-interval '31 days',current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'cloud','queued_untaken',200);
create function pg_temp.old_rows() returns text language sql as $$
  select (select count(*) from atum_private.matrix_watchdog_holds where agent=current_setting('f.agent')::uuid and held_until<clock_timestamp()-interval '1 day')::text||':'||
    (select count(*) from atum_private.matrix_watchdog_events where agent=current_setting('f.agent')::uuid and at<clock_timestamp()-interval '30 days')::text
$$;
select is(pg_temp.old_rows(),'1:1','an expired hold and an old event are in place');
create temporary table dry2 on commit drop as select atum.cloud_watchdog_run(true) r;
select is((select r->>'dryRun' from dry2)||':'||pg_temp.old_rows(),'true:1:1','a dry run deletes neither the expired hold nor the old event');

-- An idle cloud holder, an owner message untaken for four minutes, another destination ready: the term is stopped.
update atum_private.matrix_failover_policy set watchdog_enabled=true where singleton;
select atum.cloud_watchdog_run()::text as wd1 \gset
select is((:'wd1'::jsonb)->>'stopped','1','a run stops it');
select is(pg_temp.cloud_lease()||':'||pg_temp.holds()||':'||pg_temp.events(),'0:1:1','the term is gone, the destination is held out, one event is recorded');
select is(pg_temp.old_rows(),'0:0','and the real run did clear the expired hold and the old event (retention still works)');
select is((select reason||':'||destination||':'||(waiting_seconds between 235 and 300)::text from atum_private.matrix_watchdog_events where agent=current_setting('f.agent')::uuid),
  'queued_untaken:cloud:true','the event says why, where and how long it waited');
select is(pg_temp.status()->'destinations'->'cloud'->>'state'||':'||(pg_temp.status()->'destinations'->'cloud'->>'reason'),'degraded:execution_failed',
  'status shows the held destination as degraded, with the contract''s execution_failed reason');
select is(pg_temp.status()->>'desired','mac:22222222-2222-4222-8222-222222222222','and the next destination is the desired one');
create temporary table a_next on commit drop as select pg_temp.local_acquire(current_setting('p.local_a')::uuid) r;
select is((select r->>'held' from a_next),'true','which takes the agent on its next attempt, with no dwell: nobody is holding');
select is((select r->>'held' from (select pg_temp.cloud_acquire() r) x),'false','the held cloud destination cannot take it back');
select is(atum.cloud_watchdog_run()->>'stopped','0','a second run finds nothing to do');
-- The hold is a time, not a tombstone.
update atum_private.matrix_watchdog_holds set held_until=clock_timestamp()-interval '1 second' where agent=current_setting('f.agent')::uuid;
select is(pg_temp.holds(),0,'a hold past its time is not a hold');
select ok(not atum_private.matrix_watchdog_held(current_setting('f.agent')::uuid,'cloud',clock_timestamp()),'and the destination competes again');
select is((select string_agg(column_name,',' order by ordinal_position) from information_schema.columns
  where table_schema='atum_private' and table_name='matrix_watchdog_events'),'id,at,owner,agent,destination,reason,waiting_seconds',
  'an event carries no room, event, sender or text');

-- What the watchdog must not touch.
select pg_temp.cloud_holds(interval '1 minute');
select pg_temp.queue('queued','$wd2',interval '4 minutes');
select is(atum.cloud_watchdog_run()->>'stopped'||':'||(atum.cloud_watchdog_run()->>'considered'),'0:0','a term younger than the stall time is never touched, whatever is waiting');
select pg_temp.cloud_holds(interval '10 minutes');
select pg_temp.queue('queued','$wd3',interval '1 minute');
select is(atum.cloud_watchdog_run()->>'stopped','0','a message that has waited under the stall time is not stalled');
-- Review fix 1: a message that only waited behind the previous turn has not been takeable for the stall time.  The
-- term is ten minutes old, the message was queued four minutes ago behind a long turn, and that turn ended and was
-- published a few seconds ago: the holder is idle only since then, and the controller takes the message in a moment.
create function pg_temp.previous_turn(p_event text,p_settled_ago interval) returns void language plpgsql as $$
declare v_fence uuid:=gen_random_uuid();
begin
  insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,fence,state,expires_at,lease_token,
      published_event,transaction_id)
    select '!wd:test',p_event,current_setting('f.agent')::uuid,current_setting('f.owner')::uuid,current_setting('f.executor')::uuid,repeat('9',64),
      'OWNER',x.device,v_fence,'completed',clock_timestamp()+interval '1 minute',pg_temp.term(),p_event||'-published',gen_random_uuid()
    from atum.matrix_executors x where x.id=current_setting('f.executor')::uuid;
  insert into atum_private.cloud_invocation_outcomes(invocation,outcome,compute_seconds,settled_at)
    values(v_fence,'answered',1,clock_timestamp()-p_settled_ago);
end $$;
delete from atum_private.matrix_watchdog_events where agent=current_setting('f.agent')::uuid;
select pg_temp.cloud_holds(interval '10 minutes');
select pg_temp.queue('queued','$wd3b',interval '4 minutes');
select pg_temp.previous_turn('$prev1',interval '5 seconds');
select ok(not atum_private.matrix_cloud_holder_busy(current_setting('f.agent')::uuid,current_setting('f.executor')::uuid,pg_temp.term()),
  'the holder is idle: the turn before the message is completed and published');
create temporary table wd_behind on commit drop as select atum.cloud_watchdog_run() r;
select is((select r->>'stopped' from wd_behind)||':'||pg_temp.cloud_lease()||':'||pg_temp.events(),'0:1:0',
  'a queued message that waited behind a turn that ended seconds ago does not stop a healthy idle holder');
update atum_private.cloud_invocation_outcomes set settled_at=clock_timestamp()-interval '4 minutes'
  where invocation=(select fence from atum.matrix_invocations where agent=current_setting('f.agent')::uuid and event='$prev1');
create temporary table wd_idle_long on commit drop as select atum.cloud_watchdog_run() r;
select is((select r->>'stopped' from wd_idle_long)||':'||pg_temp.cloud_lease(),'1:0',
  'but a holder that has been idle for the stall time with the message takeable is stopped');
select is((select reason||':'||(waiting_seconds between 235 and 250)::text from atum_private.matrix_watchdog_events where agent=current_setting('f.agent')::uuid order by id desc limit 1),
  'queued_untaken:true','and the wait is counted from when the holder became idle, not from when the message was queued');
-- The same through the outbox: the previous item of the queue was committed ten seconds ago.
select pg_temp.cloud_holds(interval '10 minutes');
select pg_temp.queue('queued','$wd3c',interval '4 minutes');
insert into atum_private.cloud_agent_queue(owner_principal,agent_principal,source,room_id,event_id,request_hash,origin_kind,sender_device,
    enqueued_at,state,terminal_reason)
  values(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'matrix','!wd:test','$wd-prev',repeat('a',64),'other','OWNER',
    clock_timestamp()-interval '9 minutes','dropped','failed');
insert into atum_private.cloud_agent_outbox(outbox_id,owner_principal,agent_principal,queue_seq,kind,status_code,body_sha256,body_key,transaction_id,
    home_generation,lease_generation,room_id,event_id,state,created_at)
  select gen_random_uuid(),current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,q.seq,'status','failed',repeat('b',64),'k',gen_random_uuid(),
    0,1,'!wd:test','$wd-prev','committed',clock_timestamp()-interval '10 seconds'
  from atum_private.cloud_agent_queue q where q.agent_principal=current_setting('f.agent')::uuid and q.event_id='$wd-prev';
select is(atum.cloud_watchdog_run()->>'stopped'||':'||pg_temp.cloud_lease(),'0:1','an item the agent committed ten seconds ago also restarts the wait');
update atum_private.cloud_agent_outbox set created_at=clock_timestamp()-interval '4 minutes' where agent_principal=current_setting('f.agent')::uuid and room_id='!wd:test';
select is(atum.cloud_watchdog_run()->>'stopped'||':'||pg_temp.cloud_lease(),'1:0','and once that is older than the stall time the message is stalled');

-- Cross-family review (10-17), claimed BLOCKER: "queued_untaken never fires for a holder with no idle marker (NULL), because
-- greatest(.., NULL) is NULL".  Rejected: PostgreSQL's GREATEST and LEAST skip NULL arguments and return NULL only when every
-- argument is NULL (unlike Oracle and MySQL).  These cases pin the behaviour so a rewrite cannot turn it into the claimed one.
-- (1) A fresh agent: a new term, no settled outcome under it, no outbox row at all, a message queued 4 minutes ago, a ready Mac.
delete from atum_private.matrix_watchdog_events where agent=current_setting('f.agent')::uuid;
select pg_temp.cloud_holds(interval '10 minutes');
delete from atum_private.cloud_agent_outbox where agent_principal=current_setting('f.agent')::uuid;
select pg_temp.queue('queued','$cf-fresh',interval '4 minutes');
select ok(atum_private.cloud_holder_idle_since(current_setting('f.agent')::uuid,current_setting('f.executor')::uuid,pg_temp.term()) is null,
  'a fresh holder has no idle marker: no outcome settled under its term and no outbox row');
select ok(atum.cloud_watchdog_run(true)->>'wouldStop'='1','a dry run sees it as stalled');
create temporary table cf_fresh on commit drop as select atum.cloud_watchdog_run() r;
select is((select r->>'stopped' from cf_fresh)||':'||pg_temp.cloud_lease()||':'||pg_temp.holds()||':'||pg_temp.events(),'1:0:1:1',
  'with a NULL idle marker the watchdog stops the deaf holder exactly once (term gone, destination held, one event)');
select is((select reason||':'||(waiting_seconds between 235 and 300)::text from atum_private.matrix_watchdog_events where agent=current_setting('f.agent')::uuid),
  'queued_untaken:true','counted from the message and the term, the later of which is the message 4 minutes ago');
select is(atum.cloud_watchdog_run()->>'stopped','0','and a second run finds nothing more to do');
-- (2) The inner variant: the newest five outbox rows are all unpublished (published_at is NULL), so greatest(created_at, published_at)
-- is evaluated with a NULL.  The rows still mark the holder's last activity, by created_at.
select pg_temp.cloud_holds(interval '10 minutes');
delete from atum_private.cloud_agent_outbox where agent_principal=current_setting('f.agent')::uuid;
select pg_temp.queue('queued','$cf-inner',interval '4 minutes');
insert into atum_private.cloud_agent_outbox(outbox_id,owner_principal,agent_principal,kind,body_sha256,body_key,transaction_id,lease_generation,room_id,event_id,state,created_at)
  select gen_random_uuid(),current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'answer',repeat('b',64),'k',gen_random_uuid(),1,'!wd:test','$cf-ob'||g,'committed',
    clock_timestamp()-interval '10 seconds'-g*interval '1 second'
  from generate_series(1,5) g;
select ok(atum_private.cloud_holder_idle_since(current_setting('f.agent')::uuid,current_setting('f.executor')::uuid,pg_temp.term())
    >clock_timestamp()-interval '30 seconds',
  'five unpublished outbox rows (NULL published_at) still give an idle marker: the newest created_at, not NULL');
select is(atum.cloud_watchdog_run()->>'stopped'||':'||pg_temp.cloud_lease(),'0:1',
  'so recent unpublished activity restarts the wait: the message has not been takeable for the stall time');
update atum_private.cloud_agent_outbox set created_at=created_at-interval '4 minutes' where agent_principal=current_setting('f.agent')::uuid;
select is(atum.cloud_watchdog_run()->>'stopped'||':'||pg_temp.cloud_lease(),'1:0','and once the newest unpublished row is older than the stall time the holder is stopped');
-- (3) A row published after it was created: the later of the two counts.
select pg_temp.cloud_holds(interval '10 minutes');
delete from atum_private.cloud_agent_outbox where agent_principal=current_setting('f.agent')::uuid;
select pg_temp.queue('queued','$cf-pub',interval '4 minutes');
insert into atum_private.cloud_agent_outbox(outbox_id,owner_principal,agent_principal,kind,body_sha256,body_key,transaction_id,lease_generation,room_id,event_id,state,
    published_event,created_at,published_at)
  values(gen_random_uuid(),current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'answer',repeat('b',64),'k',gen_random_uuid(),1,'!wd:test','$cf-pub1','published',
    '$cf-pub1-event',clock_timestamp()-interval '5 minutes',clock_timestamp()-interval '20 seconds');
select is(atum.cloud_watchdog_run()->>'stopped'||':'||pg_temp.cloud_lease(),'0:1','a row created five minutes ago and published 20 seconds ago restarts the wait from its publication');

select pg_temp.cloud_holds(interval '10 minutes');
select pg_temp.queue('queued','$wd4',interval '4 minutes');
select pg_temp.busy_cloud('$wd-busy');
select is(atum.cloud_watchdog_run()->>'stopped'||':'||pg_temp.cloud_lease(),'0:1','a busy holder with a waiting message (it is serving the one before) is never touched');
select pg_temp.idle_cloud();
update atum_private.matrix_lease_attempts set attempted_at=clock_timestamp()-interval '3 minutes' where executor=current_setting('p.local_a')::uuid;
create temporary table no_alt on commit drop as select atum.cloud_watchdog_run() r;
select is((select r->>'stopped'||':'||(r->>'noAlternative') from no_alt),'0:1','with no other destination ready, the only one is left alone');
select is(pg_temp.cloud_lease(),1,'and keeps its term');
select pg_temp.fresh_a();
select pg_temp.policy_next('23800000-0000-4000-8000-000000000020','["cloud","mac:22222222-2222-4222-8222-222222222222","mac:33333333-3333-4333-8333-333333333333"]','["mac:22222222-2222-4222-8222-222222222222","mac:33333333-3333-4333-8333-333333333333"]');
select is(atum.cloud_watchdog_run()->>'noAlternative','1','destinations the owner turned off are not alternatives');
select pg_temp.policy_next('23800000-0000-4000-8000-000000000021','["cloud","mac:22222222-2222-4222-8222-222222222222","mac:33333333-3333-4333-8333-333333333333"]','[]');

-- take_stalled and dispatch_stalled.
select pg_temp.cloud_holds(interval '10 minutes');
select pg_temp.queue('taken','$wd5',interval '4 minutes');
select is(atum.cloud_watchdog_run()->>'stopped','1','a message taken and not dispatched for the stall time stops the holder');
select is((select reason from atum_private.matrix_watchdog_events where agent=current_setting('f.agent')::uuid order by id desc limit 1),'take_stalled','as take_stalled');
select pg_temp.wd_reset();
delete from atum_private.matrix_watchdog_events where agent=current_setting('f.agent')::uuid;
select pg_temp.cloud_acquire();
create temporary table wd_turn on commit drop as select pg_temp.inv('claim','$wd6') r;
create temporary table wd_disp on commit drop as select pg_temp.inv('dispatch','$wd6',jsonb_build_object('invocationId',(select r->>'invocationId' from wd_turn))) r;
select pg_temp.old_term(interval '10 minutes');
update atum.cloud_admission_reservations set created_at=clock_timestamp()-interval '4 minutes' where id=(select (r->'budget'->>'reservationId')::uuid from wd_disp);
select pg_temp.fresh_a();
select atum.cloud_admission_model_reserve((select (r->'budget'->>'reservationId')::uuid from wd_disp),'m-wd','default',100);
select is(atum.cloud_watchdog_run()->>'stopped'||':'||pg_temp.cloud_lease(),'0:1','a dispatched turn that has made a model call is making progress and is not judged');
-- The release re-checks under the reservation's row lock, which every model call takes: a call allocated after the
-- watchdog looked means the turn is no longer stalled, and the release changes nothing.
select is(atum_private.cloud_watchdog_release_turn((select (r->'budget'->>'reservationId')::uuid from wd_disp),(select (r->>'invocationId')::uuid from wd_turn)),false,
  'a turn that has made a call since the watchdog looked is not released');
select is((select state from atum.cloud_admission_reservations where id=(select (r->'budget'->>'reservationId')::uuid from wd_disp))||':'||
  (select state from atum.matrix_invocations where fence=(select (r->>'invocationId')::uuid from wd_turn)),'open:dispatched','and nothing of it changed');
delete from atum.cloud_admission_model_calls where reservation=(select (r->'budget'->>'reservationId')::uuid from wd_disp);
select pg_temp.fresh_a();
create temporary table wd_term on commit drop as select pg_temp.term()::text t;
select is(atum.cloud_watchdog_run()->>'stopped'||':'||pg_temp.cloud_lease(),'1:0','one that has made none for the stall time is stopped even though its holder is busy');
select is((select reason from atum_private.matrix_watchdog_events where agent=current_setting('f.agent')::uuid order by id desc limit 1),'dispatch_stalled','as dispatch_stalled');
-- Review fix 2: the stop ENDS the stalled turn.  It used to leave the reservation open: the next dispatch for the agent was
-- refused as busy for the reservation's whole life, and at expiry the owner was charged its full compute window for a turn
-- the platform killed before it made a model call.
select is((select state||':'||settled_outcome||':'||settled_model_micro_protons||':'||settled_compute_seconds from atum.cloud_admission_reservations
  where id=(select (r->'budget'->>'reservationId')::uuid from wd_disp)),'settled:uncertain:0:0',
  'the stalled turn''s reservation is settled at 0 Protons and 0 compute seconds, as an uncertain completion');
select is(pg_temp.avail()||':'||pg_temp.compute(),'1130:0:228','the grant is where it was before the turn: nothing held, nothing used');
select is((select state from atum.matrix_invocations where fence=(select (r->>'invocationId')::uuid from wd_turn)),'completed','the invocation is completed');
select is((select outcome||':'||compute_seconds from atum_private.cloud_invocation_outcomes where invocation=(select (r->>'invocationId')::uuid from wd_turn)),'uncertain:0',
  'with its outcome recorded');
select ok(not exists(select 1 from atum_private.cloud_model_grants g join atum.cloud_admission_reservations r on r.id=g.reservation
    where g.invocation=(select (w.r->>'invocationId')::uuid from wd_turn w) and r.state='open'),'and no reservation of it is left open');
select is((select r->>'state' from (select atum.cloud_admission_reserve(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
    '{"kind":"turn","roomId":"!wd:test","eventId":"$wd-next"}','turn:wd-next',600,60) r) x),'reserved',
  'the next dispatch for the agent is admitted, not refused as busy');
update atum.cloud_admission_reservations set expires_at=clock_timestamp()-interval '1 second' where id=(select (r->'budget'->>'reservationId')::uuid from wd_disp);
select atum_private.cloud_admission_expire_owner(current_setting('f.owner')::uuid,10);
select is(pg_temp.compute(),'60:228','even past its deadline the stopped reservation is not charged a second time (only the next dispatch holds its 60)');
select atum.cloud_admission_settle((select id from atum.cloud_admission_reservations where idempotency_key='turn:wd-next'),'complete:wd-next','[]',0);
-- The controller that is told the term is gone abandons the item; its completion (outcome uncertain, no seconds) replays
-- the settlement instead of conflicting with it.  Any other outcome does conflict.
create function pg_temp.stale_complete(p_outcome text) returns jsonb language sql as $$
  select atum.cloud_controller_invocation('16100000-0000-4000-8000-000000000001',jsonb_build_object('operation','complete',
    'executorId',current_setting('f.executor'),'roomId','!bill:test','eventId','$wd6','requestHash',repeat('a',64),'senderDevice','OWNER','protocol',3,
    'admission','automatic','leaseToken',(select t from wd_term),'invocationId',(select r->>'invocationId' from wd_turn),'outcome',p_outcome,
    'usage',jsonb_build_object('computeSeconds',0)))
$$;
select is((select r->>'outcome' from (select pg_temp.stale_complete('uncertain') r) x),'uncertain','the abandon of that item replays the stop''s settlement');
select is(pg_temp.err($$select pg_temp.stale_complete('failed')$$),'P0001:cloud_request_conflict','a completion that names another outcome does not');
select is(pg_temp.compute(),'0:228','and nothing moved');
-- Review fix 5: a hold stands only while another enabled destination is eligible to take over.  After a stop Mac A is the
-- alternative; if it goes away inside the hold, the held cloud competes again at once instead of leaving the agent
-- unserved for the rest of hold_minutes.
select pg_temp.cloud_holds(interval '10 minutes');
select pg_temp.queue('queued','$h5',interval '4 minutes');
select is(atum.cloud_watchdog_run()->>'stopped','1','a stalled cloud holder is stopped while Mac A is ready');
create temporary table h5_a on commit drop as select pg_temp.local_acquire(current_setting('p.local_a')::uuid) r;
select is((select r->>'held' from h5_a),'true','and Mac A takes the agent');
select is(pg_temp.status()->'destinations'->'cloud'->>'state'||':'||(pg_temp.status()->'destinations'->'cloud'->>'reason'),'degraded:execution_failed',
  'the hold stands while Mac A is eligible');
select is((select r->>'held' from (select pg_temp.cloud_acquire() r) x),'false','and the held cloud cannot take the agent back');
-- Mac A goes to sleep: no attempt for three minutes, and its term runs out.
update atum_private.matrix_lease_attempts set attempted_at=clock_timestamp()-interval '3 minutes' where executor=current_setting('p.local_a')::uuid;
delete from atum_private.matrix_executor_leases where agent=current_setting('f.agent')::uuid;
select is(pg_temp.status()->'destinations'->'cloud'->>'state'||':'||(pg_temp.status()->>'desired'),'ready:cloud',
  'with no other destination eligible the hold no longer stands: the cloud is ready and desired');
select is(pg_temp.holds(),1,'(the hold row itself is still there, with minutes left)');
create temporary table h5_cloud on commit drop as select pg_temp.cloud_acquire() r;
select is((select r->>'held' from h5_cloud),'true','so the cloud answers the agent again');
-- Mac A wakes: the hold applies again, and the cloud, now idle, hands the term over.
select pg_temp.local_acquire(current_setting('p.local_a')::uuid);
select is(pg_temp.status()->'destinations'->'cloud'->>'state'||':'||(pg_temp.status()->>'desired'),'yielding:mac:22222222-2222-4222-8222-222222222222',
  'when Mac A is back the hold stands again and the cloud is asked to hand the term over');
select is((select r->'selection'->>'yield' from (select pg_temp.cloud_acquire(pg_temp.term()::text) r) x),'true','and it yields at its next renewal');

-- Review fix 4: the dwell is continuous ELIGIBILITY.  The cloud keeps attempting while it is held out (it is told
-- not_preferred each time), and those attempts used to extend its streak, so the minute the hold ended it was "eligible
-- for twenty minutes", outranked the healthy Mac and was reinstated with no dwell at all.
create function pg_temp.cloud_streak_start(p_ago interval) returns void language sql as $$
  update atum_private.matrix_lease_attempts set eligible_since=clock_timestamp()-p_ago where executor=current_setting('f.executor')::uuid
$$;
create function pg_temp.cloud_streak_null() returns boolean language sql as $$
  select eligible_since is null from atum_private.matrix_lease_attempts where executor=current_setting('f.executor')::uuid
$$;
select pg_temp.cloud_holds(interval '10 minutes');
select pg_temp.cloud_streak_start(interval '20 minutes');
select pg_temp.queue('queued','$h4',interval '4 minutes');
select is(atum.cloud_watchdog_run()->>'stopped','1','the cloud, eligible and attempting for twenty minutes, is stopped');
select pg_temp.local_acquire(current_setting('p.local_a')::uuid);
select pg_temp.cloud_acquire();
select pg_temp.cloud_acquire();
select ok(pg_temp.cloud_streak_null(),'attempts while the destination is held out end its streak');
update atum_private.matrix_watchdog_holds set held_until=clock_timestamp()-interval '1 second' where agent=current_setting('f.agent')::uuid;
create temporary table h4_a1 on commit drop as select pg_temp.local_acquire(current_setting('p.local_a')::uuid,pg_temp.term()::text) r;
select is((select r->>'held'||':'||(r->'selection'->>'yield') from h4_a1),'true:false',
  'when the hold ends the healthy holder is NOT told to yield: the cloud has not been eligible for the dwell time');
select is((select r->>'held' from (select pg_temp.cloud_acquire() r) x),'false','and the cloud is told to wait: Mac A holds the term');
select ok(not pg_temp.cloud_streak_null(),'its streak starts at its first eligible attempt');
select is((select r->'selection'->>'yield' from (select pg_temp.local_acquire(current_setting('p.local_a')::uuid,pg_temp.term()::text) r) x),'false','and a minute later the holder still keeps the term');
select pg_temp.cloud_streak_start(interval '6 minutes');
select pg_temp.cloud_acquire();
select is((select r->'selection'->>'yield'||':'||(r->'selection'->>'reason') from (select pg_temp.local_acquire(current_setting('p.local_a')::uuid,pg_temp.term()::text) r) x),
  'true:higher_priority','after five minutes of continuous eligibility the cloud outranks it, as before');
-- Any ineligibility ends a streak, not only a hold: an attempt made while the agent is held for its lapsed remedy does too
-- (see the entitlement block below).

-- A Mac holder, and an agent without a policy, are not the watchdog's.
select pg_temp.wd_reset();
delete from atum_private.matrix_watchdog_holds where agent=current_setting('f.agent')::uuid;
select pg_temp.local_acquire(current_setting('p.local_a')::uuid);
select pg_temp.old_term(interval '10 minutes');
select pg_temp.queue('queued','$wd7',interval '4 minutes');
select is(atum.cloud_watchdog_run()->>'considered'||':'||(atum.cloud_watchdog_run()->>'stopped'),'0:0','a Mac-held term is not considered: the server has nothing to judge it by');

-- Wallet eligibility no longer lapses with the historical commercial trial.
select is(atum.cloud_entitlement(current_setting('f.owner')::uuid)->>'effective','paid',
 'wallet access keeps the compatible paid entitlement independently of trials');
create function pg_temp.writes() returns bigint language sql as $$
  select coalesce(sum(n_tup_ins+n_tup_upd+n_tup_del),0)::bigint from pg_stat_xact_user_tables where schemaname in ('atum','atum_private','ledger','public','auth')
$$;
create function pg_temp.mark_writes() returns void language sql as $$ select set_config('w.mark',pg_temp.writes()::text,true) $$;
-- ══ (d) Destination-null deletion of a busy term: already fixed by 0235; proven for a Mac holder ═════════
select pg_temp.reset_state();
update atum.cloud_trials set state='active',starts_at=clock_timestamp()-interval '1 day',ends_at=clock_timestamp()+interval '6 days' where owner=current_setting('f.owner')::uuid;
select pg_temp.local_acquire(current_setting('p.local_b')::uuid);
create temporary table b_term on commit drop as select token from atum_private.matrix_executor_leases where agent=current_setting('f.agent')::uuid;
select is((select count(*)::integer from b_term),1,'Mac B holds the agent');
insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,fence,state,expires_at,lease_token)
  select '!dnull:test','$busy',current_setting('f.agent')::uuid,current_setting('f.owner')::uuid,current_setting('p.local_b')::uuid,repeat('9',64),
    'MAC-B',x.device,gen_random_uuid(),'dispatched',clock_timestamp()+interval '20 minutes',(select token from b_term)
  from atum.matrix_executors x where x.id=current_setting('p.local_b')::uuid;
select ok(atum_private.matrix_cloud_holder_busy(current_setting('f.agent')::uuid,current_setting('p.local_b')::uuid,(select token from b_term)),'and is running a turn');
update atum_private.device_services set state='revoked',revoked_at=clock_timestamp(),revoke_seq=revoke_seq+1 where device_service_id='33333333-3333-4333-8333-333333333333';
select is(atum_private.matrix_execution_destination(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,current_setting('p.local_b')::uuid),null,
  'its device was revoked: it has no destination');
select is(pg_temp.local_acquire(current_setting('p.local_b')::uuid,(select token::text from b_term))->>'reason','not_eligible','its renewal is refused');
select is((select token from atum_private.matrix_executor_leases where agent=current_setting('f.agent')::uuid),(select token from b_term),
  'but the busy holder''s term is not deleted');
select pg_temp.mark_writes();
select pg_temp.status();
select is(pg_temp.writes()-current_setting('w.mark')::bigint,0::bigint,'a status read writes nothing');
select is((select token from atum_private.matrix_executor_leases where agent=current_setting('f.agent')::uuid),(select token from b_term),'and does not delete it');
create temporary table cloud_asks on commit drop as select pg_temp.cloud_acquire() r;
select is((select r->>'held' from cloud_asks),'false','another executor asking for the agent is refused');
select is((select token from atum_private.matrix_executor_leases where agent=current_setting('f.agent')::uuid),(select token from b_term),'and does not clear a busy holder''s term');
update atum.matrix_invocations set state='completed',published_event='$dnull-done' where agent=current_setting('f.agent')::uuid and room='!dnull:test';
select pg_temp.cloud_acquire();
select is((select count(*)::integer from atum_private.matrix_executor_leases where agent=current_setting('f.agent')::uuid and executor=current_setting('p.local_b')::uuid),0,
  'once the turn is over the stale term of a holder with no destination is cleared by the next executor''s attempt');

select * from finish();
rollback;
