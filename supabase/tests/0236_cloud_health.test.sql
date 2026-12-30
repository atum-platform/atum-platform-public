-- 0236 cloud health facts (reliability program R7): atum.cloud_health() counts, the lease term
-- log behind "takeovers per day", and visible-but-unchanged admission denials.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql

create function pg_temp.invoke(input jsonb) returns jsonb language sql as $$
  select atum.cloud_controller_operation(
    '16100000-0000-4000-8000-000000000001',repeat('c',64),'invocations',
    current_setting('f.executor')::uuid,
    jsonb_build_object('executorId',current_setting('f.executor'),'protocol',3) || input
  )
$$;
create function pg_temp.claim(p_room text,p_event text,p_hash text) returns jsonb language sql as $$
  select pg_temp.invoke(jsonb_build_object('operation','claim','roomId',p_room,'eventId',p_event,
    'requestHash',repeat(p_hash,64),'senderDevice','OWNER','admission','automatic',
    'leaseToken',(select r->>'leaseToken' from fl)))
$$;
create function pg_temp.dispatch(p_room text,p_event text,p_hash text,p_invocation text) returns jsonb language sql as $$
  select pg_temp.invoke(jsonb_build_object('operation','dispatch','roomId',p_room,'eventId',p_event,
    'requestHash',repeat(p_hash,64),'senderDevice','OWNER','admission','automatic',
    'leaseToken',(select r->>'leaseToken' from fl),'invocationId',p_invocation))
$$;
create function pg_temp.complete(p_room text,p_event text,p_hash text,p_invocation text,p_outcome text) returns jsonb language sql as $$
  select pg_temp.invoke(jsonb_build_object('operation','complete','roomId',p_room,'eventId',p_event,
    'requestHash',repeat(p_hash,64),'senderDevice','OWNER','admission','automatic',
    'leaseToken',(select r->>'leaseToken' from fl),'invocationId',p_invocation,'outcome',p_outcome,
    'usage',jsonb_build_object('computeSeconds',0)))
$$;
create function pg_temp.health() returns jsonb language sql as $$ select atum.cloud_health() $$;

-- ── Surface and privileges ─────────────────────────────────────────────────────────────
select is((select p.provolatile::text from pg_proc p where p.oid='atum.cloud_health()'::regprocedure),'s',
  'cloud_health is STABLE, so it can only read');
select ok(has_function_privilege('ledger_monitor','atum.cloud_health()','EXECUTE')
    and not has_function_privilege('service_role','atum.cloud_health()','EXECUTE')
    and not has_function_privilege('authenticated','atum.cloud_health()','EXECUTE')
    and not has_function_privilege('anon','atum.cloud_health()','EXECUTE')
    and not has_function_privilege('public','atum.cloud_health()','EXECUTE'),
  'only the read-only monitor login role may execute cloud_health');
-- Privilege functions, not `set role`: the CI database user is not a member of ledger_monitor,
-- and the definer function needs only EXECUTE plus USAGE on its schema.
select ok(has_function_privilege('ledger_monitor','atum.cloud_health()','EXECUTE')
    and has_schema_privilege('ledger_monitor','atum','USAGE'),
  'the monitor role can read the health facts');
select ok(not has_table_privilege('ledger_monitor','atum.matrix_agents','SELECT'),
  'the monitor role still has no table privilege in atum');
select ok(not has_table_privilege('ledger_monitor','atum_private.matrix_lease_term_log','SELECT'),
  'nor in atum_private');

-- ── Counts only: no identifier, name, room or content ──────────────────────────────────
select ok(pg_temp.health()::text !~ '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}' and pg_temp.health()::text !~ '[@!$]',
  'the health facts carry no UUID, user id, room or event id');
select is((select count(*)::integer from jsonb_path_query(pg_temp.health(),'strict $.** ? (@.type()=="string")')),1,
  'the only string in the health facts is the profile name');
select is(pg_temp.health()->>'profile','atum.cloud-health/1','the profile is versioned');

-- ── Baseline: the fixture's agent is a primary cloud agent holding its cloud term ───────
select is((pg_temp.health()#>>'{cloud,agents}')::integer,1,'one provisioned cloud agent');
select is((pg_temp.health()#>>'{cloud,primary}')::integer,1,'cloud is its primary destination (cloud mode, no policy)');
select is((pg_temp.health()#>>'{cloud,no_term}')::integer,0,'it holds a live cloud term');
select is((pg_temp.health()#>>'{cloud,mac_holding}')::integer,0,'no Mac holds its term');
select is((pg_temp.health()#>>'{cloud,presence_silent}')::integer,0,'the controller was just seen');
select is((pg_temp.health()#>>'{cloud,takeovers_24h_max}')::integer,0,'a first term is not a takeover');
select is((pg_temp.health()#>>'{cloud,terms_24h}')::integer,1,'the cloud term was logged once');
select is((select executor_kind||':'||takeover::text from atum_private.matrix_lease_term_log),'cloud:false',
  'the first term is recorded as a cloud term, not a takeover');
select is((pg_temp.health()#>>'{hygiene,cloud_mode_without_enrollment}')::integer,0,'no cloud-mode agent lacks an enrollment');
select is((pg_temp.health()#>>'{hygiene,active_runtime_revisions}')::integer,1,'the fixture has one active runtime revision');

-- ── Admission denials: visible, and nobody is denied who was not ───────────────────────
-- busy is a wait, not a denial: it still raises, and nothing is recorded.
create temporary table busy_claim on commit drop as select pg_temp.claim('!busy:test','$busy','e') r;
select throws_ok($$select pg_temp.dispatch('!busy:test','$busy','e',(select r->>'invocationId' from busy_claim))$$,
  'P0001','matrix_denied','a second concurrent task is still refused as busy');
select is((select count(*)::integer from atum_private.cloud_admission_denial_log),0,'busy is not recorded as a denial');

-- Free the fixture's only slot, then make the dispatch ceiling larger than any funding.
select is(pg_temp.complete('!files:test','$files','a',current_setting('f.invocation'),'answered')->>'outcome','answered',
  'the fixture turn settles');
select is((pg_temp.health()#>>'{turns,answered_24h}')::integer,1,'one answered turn is counted');
select set_config('health.wallet_hold',(ledger.hold(current_setting('f.owner')::uuid,
 (ledger._balances(current_setting('f.owner')::uuid)->>'available')::bigint,'usage','health-wallet-exhaustion')->>'hold'),true);
update atum_private.cloud_dispatch_policy set model_ceiling_micro_protons=1000000;
create temporary table deny_claim on commit drop as select pg_temp.claim('!deny:test','$deny','b') r;
select is(pg_temp.dispatch('!deny:test','$deny','b',(select r->>'invocationId' from deny_claim)),
  '{"_cloudError":{"status":403,"reason":"budget_exhausted"}}'::jsonb,
  'a funding denial comes back as the committed 403 budget_exhausted envelope');
-- Who is denied is decided by the unchanged inner function: it still raises, with the same detail.
create temporary table inner_denial(message text,detail text) on commit drop;
do $$
declare v_message text; v_detail text;
begin
  begin
    perform atum_private.cloud_controller_invocation_pre_0236('16100000-0000-4000-8000-000000000001',
      jsonb_build_object('operation','dispatch','executorId',current_setting('f.executor'),'protocol',3,
        'roomId','!deny:test','eventId','$deny','requestHash',repeat('b',64),'senderDevice','OWNER','admission','automatic',
        'leaseToken',(select r->>'leaseToken' from fl),'invocationId',(select r->>'invocationId' from deny_claim)));
  exception when raise_exception then
    get stacked diagnostics v_message = message_text, v_detail = pg_exception_detail;
    insert into inner_denial values(v_message,v_detail);
  end;
end $$;
select is((select message||':'||detail from inner_denial),'matrix_denied:budget_exhausted',
  'the inner function still raises matrix_denied with the same detail');
select is((select denials||':'||reason from atum_private.cloud_admission_denial_log),'1:budget_exhausted',
  'the denial is recorded once, with its reason');
select is((select count(*)::integer from atum.cloud_admission_denials),0,
  'the idempotent denial row is still rolled back, exactly as before');
select is((select count(*)::integer from atum.cloud_admission_reservations
    where idempotency_key like 'turn:!deny:test:$deny:%'),0,'nothing was reserved for the denied dispatch');
select is((select state from atum.matrix_invocations where room='!deny:test' and event='$deny'),'claimed',
  'the invocation stays claimed, as when the raise rolled the dispatch back');
select is(pg_temp.dispatch('!deny:test','$deny','b',(select r->>'invocationId' from deny_claim))->'_cloudError'->>'reason',
  'budget_exhausted','the same dispatch is denied again');
select is((select denials from atum_private.cloud_admission_denial_log),2,'the hourly counter grows, not the row count');
select is((pg_temp.health()#>>'{admission,denied_1h}')::integer,2,'health counts the denials of the last hour');
select is((pg_temp.health()#>>'{admission,budget_exhausted_24h}')::integer,2,'and by reason');

select ledger.release(current_setting('health.wallet_hold')::uuid,'health-wallet-restored');
-- Not sticky: the same event is admitted once the funding fits (the denial was never stored).
update atum_private.cloud_dispatch_policy set model_ceiling_micro_protons=600;
create temporary table admit_dispatch on commit drop as
  select pg_temp.dispatch('!deny:test','$deny','b',(select r->>'invocationId' from deny_claim)) r;
select ok((select r#>>'{grants,model,token}' is not null from admit_dispatch),
  'the same event is admitted later: a denial never sticks to its idempotency key');
select is(pg_temp.complete('!deny:test','$deny','b',(select r->>'invocationId' from deny_claim),'uncertain')->>'outcome','uncertain',
  'the turn settles as uncertain');
select is((pg_temp.health()#>>'{turns,uncertain_1h}')::integer,1,'one uncertain outcome in the last hour');

-- An entitlement lapse at dispatch is converted the same way; a claim after it, and any other denial, re-raise unchanged.
create temporary table late_claim on commit drop as select pg_temp.claim('!late:test','$late','d') r;
select ledger.hold(current_setting('f.owner')::uuid,
 (ledger._balances(current_setting('f.owner')::uuid)->>'available')::bigint,'usage','health-second-exhaustion');
select is(pg_temp.dispatch('!late:test','$late','d',(select r->>'invocationId' from late_claim)),
  '{"_cloudError":{"status":403,"reason":"budget_exhausted"}}'::jsonb,
  'an expired trial at dispatch is the committed 403 budget_exhausted envelope');
select is((select denials from atum_private.cloud_admission_denial_log where reason='budget_exhausted'),3,
  'it is recorded');
select is(pg_temp.claim('!after:test','$after','f')->>'state','claimed',
  'claim remains possible without budget; dispatch owns wallet admission');
select throws_ok($$select atum.cloud_controller_invocation('16100000-0000-4000-8000-000000000009',
    jsonb_build_object('operation','claim','executorId',current_setting('f.executor'),'protocol',3))$$,
  null,null,'a wrong controller is still refused');
select is((select count(*)::integer from atum_private.cloud_admission_denial_log),1,'a refused wrong controller is not recorded');

-- Retention is not paid on the dispatch path: an expired counter row survives further denials (a
-- scheduled routine removes it, below), and the denial still goes through service_role's entry point.
insert into atum_private.cloud_admission_denial_log(agent,owner,reason,hour,denials,first_at,last_at)
  values(current_setting('f.agent')::uuid,current_setting('f.owner')::uuid,'entitlement_required',
    date_trunc('hour',clock_timestamp()-interval '45 days'),1,clock_timestamp()-interval '45 days',clock_timestamp()-interval '45 days');
select set_config('f.late_input',(jsonb_build_object('executorId',current_setting('f.executor'),'protocol',3,'operation','dispatch',
    'roomId','!late:test','eventId','$late','requestHash',repeat('d',64),'senderDevice','OWNER','admission','automatic',
    'leaseToken',(select r->>'leaseToken' from fl),'invocationId',(select r->>'invocationId' from late_claim)))::text,true);
set local role service_role;
select is(atum.cloud_controller_operation('16100000-0000-4000-8000-000000000001',repeat('c',64),'invocations',
    current_setting('f.executor')::uuid,current_setting('f.late_input')::jsonb)->'_cloudError'->>'reason',
  'budget_exhausted','a denial through the service_role entry point is the committed envelope');
reset role;
select is((select denials from atum_private.cloud_admission_denial_log where reason='budget_exhausted'),4,'and is counted');
select is((select count(*)::integer from atum_private.cloud_admission_denial_log where hour<clock_timestamp()-interval '30 days'),1,
  'an expired denial counter survives the dispatch: the wrapper only inserts or bumps one row');

-- ── Queue and stuck-turn facts ─────────────────────────────────────────────────────────
insert into atum_private.cloud_agent_queue(owner_principal,agent_principal,source,room_id,event_id,request_hash,origin_kind,sender_device,enqueued_at,state)
  values(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'matrix','!q:test','$queued',repeat('a',64),'other','OWNER',
    clock_timestamp()-interval '10 minutes','queued');
insert into atum_private.cloud_agent_queue(owner_principal,agent_principal,source,room_id,event_id,request_hash,origin_kind,sender_device,enqueued_at,state,
    taken_lease_generation,taken_lease_token_hash,taken_at)
  values(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'matrix','!q:test','$taken',repeat('a',64),'other','OWNER',
    clock_timestamp()-interval '41 minutes','taken',1,repeat('a',43),clock_timestamp()-interval '40 minutes');
insert into atum_private.cloud_agent_queue(owner_principal,agent_principal,source,room_id,event_id,request_hash,origin_kind,sender_device,enqueued_at,state)
  values(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'matrix','!q:test','$fresh',repeat('a',64),'other','OWNER',
    clock_timestamp()-interval '1 minute','queued');
select is((pg_temp.health()#>>'{turns,unanswered_queued_5m}')::integer,1,'only the message queued over five minutes counts as unanswered');
select is((pg_temp.health()#>>'{turns,taken_over_35m}')::integer,1,'a taken item past the 30-minute turn limit counts');

-- ── Presence ───────────────────────────────────────────────────────────────────────────
update atum_private.cloud_presence set seen_at=clock_timestamp()-interval '10 minutes'
  where agent=current_setting('f.agent')::uuid;
select is((pg_temp.health()#>>'{cloud,presence_silent}')::integer,1,'a controller not seen for five minutes is silent');

-- ── Primary and policy ─────────────────────────────────────────────────────────────────
insert into atum_private.matrix_execution_policies(agent,owner,revision,destination_order,disabled,legacy_answering_mode,updated_at)
  values(current_setting('f.agent')::uuid,current_setting('f.owner')::uuid,1,
    array['mac:00000000-0000-4000-8000-000000000000','cloud'],array[]::text[],'cloud',clock_timestamp());
select is((pg_temp.health()#>>'{cloud,primary}')::integer,0,'an agent ordered behind a Mac is not cloud-primary');
-- seen_at is still ten minutes old here. The lease gate answers a displaced controller without recording
-- presence, so none of these legitimately-quiet agents may read as a silent controller.
select is((pg_temp.health()#>>'{cloud,presence_silent}')::integer,0,'a policy-backed agent ordered behind a Mac is not silent');
update atum_private.matrix_execution_policies set destination_order=array['cloud','mac:00000000-0000-4000-8000-000000000000'];
select is((pg_temp.health()#>>'{cloud,primary}')::integer,1,'cloud first is primary');
select is((pg_temp.health()#>>'{cloud,presence_silent}')::integer,1,'cloud first with a stale controller is still silent');
update atum_private.matrix_execution_policies set disabled=array['cloud'];
select is((pg_temp.health()#>>'{cloud,primary}')::integer,0,'a disabled cloud is not primary');
select is((pg_temp.health()#>>'{cloud,presence_silent}')::integer,0,'an agent with cloud disabled is not silent');
update atum_private.matrix_execution_policies set disabled=array['cloud','mac:00000000-0000-4000-8000-000000000000'];
select is((pg_temp.health()#>>'{cloud,primary}')::integer,0,'an agent with every destination disabled is paused, not cloud-primary');
select is((pg_temp.health()#>>'{cloud,presence_silent}')::integer,0,'a paused agent is not silent');
update atum_private.matrix_execution_policies set disabled=array[]::text[];

-- ── Lease terms: takeovers, renewals and a log that cannot break leasing ───────────────
insert into atum.matrix_executors(id,owner,agent,device,operation_id,state,expires_at) values
  ('23600000-0000-4000-8000-000000000001',current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'MAC-ONE',gen_random_uuid(),'active',clock_timestamp()+interval '1 hour'),
  ('23600000-0000-4000-8000-000000000002',current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'MAC-TWO',gen_random_uuid(),'active',clock_timestamp()+interval '1 hour');
create function pg_temp.hold(p_executor text,p_acquired interval) returns void language sql as $$
  delete from atum_private.matrix_executor_leases where agent=current_setting('f.agent')::uuid;
  insert into atum_private.matrix_executor_leases(agent,owner,executor,device,acquired_at,expires_at)
    values(current_setting('f.agent')::uuid,current_setting('f.owner')::uuid,p_executor::uuid,'D',clock_timestamp()-p_acquired,clock_timestamp()+interval '60 seconds')
$$;
-- Expired term rows (older than the 14 days kept) and one inside the window, all by the cloud executor.
insert into atum_private.matrix_lease_term_log(agent,owner,executor,executor_kind,token,started_at,previous_executor,takeover)
  select current_setting('f.agent')::uuid,current_setting('f.owner')::uuid,current_setting('f.executor')::uuid,'cloud',gen_random_uuid(),
      clock_timestamp()-g.age,null,false
    from (values (interval '20 days'),(interval '30 days'),(interval '40 days'),(interval '13 days')) g(age);
-- The cloud executor's own lease row was replaced when the fixture's term was written: put it back first.
select pg_temp.hold(current_setting('f.executor'),interval '1 hour');
select is((pg_temp.health()#>>'{cloud,no_term}')::integer,0,'the cloud executor holding the term is healthy');
select is((select count(*)::integer from atum_private.matrix_lease_term_log where takeover),0,'re-acquiring by the same executor is not a takeover');

select pg_temp.hold('23600000-0000-4000-8000-000000000001',interval '10 minutes');
select is((pg_temp.health()#>>'{cloud,no_term}')::integer,1,'a Mac holding the term means the cloud has none');
select is((pg_temp.health()#>>'{cloud,presence_silent}')::integer,0,'cloud first, stale presence, but a Mac holds the term: covered, not silent');
select is((pg_temp.health()#>>'{cloud,mac_holding}')::integer,1,'an idle Mac that has held the term for ten minutes is reported');
select pg_temp.hold('23600000-0000-4000-8000-000000000001',interval '1 minute');
select is((pg_temp.health()#>>'{cloud,mac_holding}')::integer,0,'a Mac that took the term a minute ago is inside the grace');
select pg_temp.hold('23600000-0000-4000-8000-000000000001',interval '10 minutes');
insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,fence,state,expires_at)
  values('!mid:test','$mid',current_setting('f.agent')::uuid,current_setting('f.owner')::uuid,'23600000-0000-4000-8000-000000000001',
    repeat('a',64),'OWNER','D',gen_random_uuid(),'dispatched',clock_timestamp()+interval '10 minutes');
select is((pg_temp.health()#>>'{cloud,mac_holding}')::integer,0,'a Mac in the middle of a turn is not reported');
update atum.matrix_invocations set expires_at=clock_timestamp()-interval '2 minutes' where event='$mid';
select is((pg_temp.health()#>>'{cloud,mac_holding}')::integer,1,'once its turn deadline has passed it is reported');
select is((pg_temp.health()#>>'{turns,stuck_dispatched_1h}')::integer,1,'a dispatched turn that outlived its deadline is stuck');
select is((pg_temp.health()#>>'{hygiene,open_expired_invocations}')::integer,
  (select count(*)::integer from atum.matrix_invocations where state in ('claimed','dispatched') and expires_at<clock_timestamp()),
  'the hygiene count of expired open invocations matches the table');

select pg_temp.hold('23600000-0000-4000-8000-000000000002',interval '5 minutes');
select pg_temp.hold('23600000-0000-4000-8000-000000000001',interval '5 minutes');
select is((pg_temp.health()#>>'{cloud,takeovers_24h_max}')::integer,3,'three takeovers so far');
select is((pg_temp.health()#>>'{cloud,agents_over_3_takeovers_24h}')::integer,0,'three takeovers is not yet flapping');
select pg_temp.hold('23600000-0000-4000-8000-000000000002',interval '5 minutes');
select is((pg_temp.health()#>>'{cloud,takeovers_24h_max}')::integer,4,'a fourth takeover');
select is((pg_temp.health()#>>'{cloud,agents_over_3_takeovers_24h}')::integer,1,'more than three in a day is flapping');

-- A renewal keeps the term (same token): no new row. A new token by the same holder is a term, not a takeover.
select count(*)::integer from atum_private.matrix_lease_term_log \gset terms_before_
update atum_private.matrix_executor_leases set expires_at=expires_at+interval '30 seconds' where agent=current_setting('f.agent')::uuid;
select is((select count(*)::integer from atum_private.matrix_lease_term_log),:terms_before_count,'a renewal does not write a term');
update atum_private.matrix_executor_leases set token=gen_random_uuid() where agent=current_setting('f.agent')::uuid;
select is((select count(*)::integer from atum_private.matrix_lease_term_log),:terms_before_count+1,'a new token starts a new term');
select is((select takeover from atum_private.matrix_lease_term_log order by id desc limit 1),false,'by the same holder it is not a takeover');

-- The log can never fail a lease call.
alter table atum_private.matrix_lease_term_log rename to matrix_lease_term_log_hidden;
select lives_ok($$select pg_temp.hold('23600000-0000-4000-8000-000000000001',interval '1 minute')$$,
  'a lease write succeeds even when the term log is unavailable');
alter table atum_private.matrix_lease_term_log_hidden rename to matrix_lease_term_log;

-- ── Retention: scheduled and bounded, never on a hot path ─────────────────────────────
-- Many lease terms were written above (takeovers, renewals, a failing log): the three expired rows are still there.
select is((select count(*)::integer from atum_private.matrix_lease_term_log where started_at<clock_timestamp()-interval '14 days'),3,
  'expired term rows survive every lease write: the lease trigger only inserts');
select is((select count(*)::integer from atum_private.matrix_lease_term_log where started_at between clock_timestamp()-interval '14 days' and clock_timestamp()-interval '12 days'),1,
  'a row inside the 14 days is there');
-- A denial counter just inside its 30 days.
insert into atum_private.cloud_admission_denial_log(agent,owner,reason,hour,denials,first_at,last_at)
  values(current_setting('f.agent')::uuid,current_setting('f.owner')::uuid,'budget_exhausted',
    date_trunc('hour',clock_timestamp()-interval '29 days'),1,clock_timestamp()-interval '29 days',clock_timestamp()-interval '29 days');
create temporary table kept_rows on commit drop as
  select (select count(*)::integer from atum_private.matrix_lease_term_log where started_at>=clock_timestamp()-interval '14 days') terms,
         (select count(*)::integer from atum_private.cloud_admission_denial_log where hour>=clock_timestamp()-interval '30 days') denials;
select is(atum_private.cloud_health_retention(1),2,'a batch of one removes at most one expired row from each log');
select is((select count(*)::integer from atum_private.matrix_lease_term_log where started_at<clock_timestamp()-interval '14 days'),2,
  'two expired term rows are left');
select is(atum_private.cloud_health_retention(),2,'the default batch removes the rest of the expired term rows and the expired denial counter');
select is(atum_private.cloud_health_retention(),0,'a run with nothing expired removes nothing');
select is((select terms from kept_rows),(select count(*)::integer from atum_private.matrix_lease_term_log),'every term inside 14 days is kept');
select is((select denials from kept_rows),(select count(*)::integer from atum_private.cloud_admission_denial_log),'every denial counter inside 30 days is kept');
select is((select count(*)::integer from atum_private.matrix_lease_term_log where started_at<clock_timestamp()-interval '14 days')
    +(select count(*)::integer from atum_private.cloud_admission_denial_log where hour<clock_timestamp()-interval '30 days'),0,
  'nothing expired is left');
select throws_ok($$select atum_private.cloud_health_retention(0)$$,'22023','invalid_request','a batch of zero is refused');
select throws_ok($$select atum_private.cloud_health_retention(20001)$$,'22023','invalid_request','and so is an unbounded one');
select ok(not has_function_privilege('service_role','atum_private.cloud_health_retention(integer)','EXECUTE')
    and not has_function_privilege('authenticated','atum_private.cloud_health_retention(integer)','EXECUTE')
    and not has_function_privilege('anon','atum_private.cloud_health_retention(integer)','EXECUTE')
    and not has_function_privilege('ledger_monitor','atum_private.cloud_health_retention(integer)','EXECUTE')
    and not has_function_privilege('public','atum_private.cloud_health_retention(integer)','EXECUTE'),
  'only the owner (pg_cron) may run the retention');
set local role service_role;
select throws_ok($$select atum_private.cloud_health_retention()$$,'42501',null,'service_role cannot run the retention');
reset role;
select ok((select count(*)=1 and min(schedule)='25 * * * *' and min(command)='select atum_private.cloud_health_retention()'
    from cron.job where jobname='atum-cloud-health-retention'),'pg_cron runs the retention once an hour');

-- ── Hygiene counts ─────────────────────────────────────────────────────────────────────
delete from atum_private.matrix_execution_policies;
update atum_private.cloud_enrollments set state='revoked' where agent=current_setting('f.agent')::uuid;
select is((pg_temp.health()#>>'{hygiene,cloud_mode_without_enrollment}')::integer,1,
  'a cloud-mode agent with no live enrollment and no policy is counted');
insert into atum_private.matrix_execution_policies(agent,owner,revision,destination_order,disabled,legacy_answering_mode,updated_at)
  values(current_setting('f.agent')::uuid,current_setting('f.owner')::uuid,1,array['cloud'],array[]::text[],'cloud',clock_timestamp());
select is((pg_temp.health()#>>'{hygiene,cloud_mode_without_enrollment}')::integer,0,'a policy-backed agent is expected to read cloud and is not counted');
select is((pg_temp.health()#>>'{hygiene,cloud_mode_policy_backed}')::integer,1,'it is counted as policy-backed');
select is((pg_temp.health()#>>'{cloud,agents}')::integer,0,'a revoked enrollment leaves the cloud population');

-- ── Read only ──────────────────────────────────────────────────────────────────────────
set transaction read only;
select lives_ok($$select atum.cloud_health()$$,'cloud_health runs in a read-only transaction');

select * from finish();
rollback;
