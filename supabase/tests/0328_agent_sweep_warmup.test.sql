begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(91);
\ir ../../scripts/cloud-file-test-fixture.sql

create function pg_temp.activity() returns jsonb language sql as $$
  select jsonb_build_object('lastOwnerEvent',jsonb_build_object('eventId','$warmup-owner:test',
      'at',floor(extract(epoch from transaction_timestamp()-interval '12 minutes')*1000)::bigint),
    'lastDialogueAt',floor(extract(epoch from transaction_timestamp()-interval '11 minutes')*1000)::bigint,
    'busy',false,'pendingWork',false,'pendingApproval',false,'typing',false)
$$;
create function pg_temp.sweep(p_input jsonb) returns jsonb language sql security definer as $$
  select atum.cloud_controller_agent_sweep('16100000-0000-4000-8000-000000000001',repeat('c',64),
    current_setting('f.executor')::uuid,p_input)
$$;
-- Exercise the same service-role boundary as Shell/controller RPCs. Only this
-- temporary test adapter changes identity; product functions remain untouched.
alter function pg_temp.sweep(jsonb) owner to service_role;

create function pg_temp.claim(p_profile text,p_request uuid) returns jsonb language sql as $$
  select pg_temp.sweep(jsonb_build_object('profile',p_profile,'operation','claim','requestId',p_request,
    'leaseToken',(select r->>'leaseToken' from fl),'activity',pg_temp.activity()))
$$;
create function pg_temp.dispatch(p_occurrence uuid) returns jsonb language sql as $$
  select pg_temp.sweep(jsonb_build_object('profile','atum.agent-sweep/1.1','operation','dispatch',
    'occurrenceId',p_occurrence,'leaseToken',(select r->>'leaseToken' from fl),'activity',pg_temp.activity()))
$$;
create function pg_temp.release(p_occurrence uuid,p_usage jsonb default null) returns jsonb language sql as $$
  select pg_temp.sweep(jsonb_build_object('profile','atum.agent-sweep/1.1','operation','release',
    'occurrenceId',p_occurrence,'leaseToken',(select r->>'leaseToken' from fl),
    'reason','invalid_result') || case when p_usage is null then '{}'::jsonb
      else jsonb_build_object('usage',p_usage) end)
$$;
create function pg_temp.release_err(p_occurrence uuid,p_usage jsonb default null) returns text
language plpgsql as $$
declare v_state text; v_msg text; v_detail text;
begin
  perform pg_temp.release(p_occurrence,p_usage); return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text,v_detail=pg_exception_detail;
  return v_state||':'||v_msg||coalesce(':'||nullif(v_detail,''),'');
end $$;
create function pg_temp.take_work() returns jsonb language sql as $$
  select atum.cloud_controller_agent('16100000-0000-4000-8000-000000000001',repeat('c',64),
    current_setting('f.executor')::uuid,jsonb_build_object('executorId',current_setting('f.executor'),
      'operation','take','leaseToken',(select r->>'leaseToken' from fl)))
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
create function pg_temp.settle_offer(p_occurrence uuid,p_seq bigint,p_outbox uuid,p_body text,
  p_finding jsonb,p_fingerprint text) returns jsonb language sql as $$
  select pg_temp.sweep(jsonb_build_object('profile','atum.agent-sweep/1.1','operation','settle',
    'occurrenceId',p_occurrence,'leaseToken',(select r->>'leaseToken' from fl),
    'resultFingerprint',p_fingerprint,
    'usage',jsonb_build_object('computeSeconds',case when exists(select 1 from atum_private.cloud_occurrences
      where id=p_occurrence and kind='warmup_nudge') then 121 else 7 end,
      'modelAttempts',1,'inputTokens',2000,
      'outputTokens',100,'modelMicroProtons',100),
    'scan',jsonb_build_object('digest',repeat('d',64),'watermarks',jsonb_build_object(
      'googleMail',null,'googleCalendar',null,'atumChats',null,'conversation','warmup-event','memory',null),
      'sources',jsonb_build_array(jsonb_build_object('source','conversation','status','ok'))),
    'ownerEventWatermark',pg_temp.activity()->'lastOwnerEvent',
    'commit',jsonb_build_object('kind','cloud','queueSeq',p_seq,'expectedHomeGeneration',coalesce((
      select generation from atum_private.cloud_agent_home
      where agent_principal=current_setting('f.agent')::uuid),0)),
    'outcome','answered','disposition','offer','urgency','normal','findingHashes',p_finding,
    'outbox',jsonb_build_object('outboxId',p_outbox,'bodySha256',p_body)))
$$;

-- Finish the foreground fixture. Warm-up work never displaces an owner turn.
select atum.cloud_controller_invocation('16100000-0000-4000-8000-000000000001',jsonb_build_object(
  'operation','complete','executorId',current_setting('f.executor'),'protocol',3,'admission','automatic',
  'leaseToken',(select r->>'leaseToken' from fl),'roomId','!files:test','eventId','$files',
  'requestHash',repeat('a',64),'senderDevice','OWNER','invocationId',current_setting('f.invocation'),
  'outcome','answered','usage',jsonb_build_object('computeSeconds',1)));
select set_config('w.assistant',(select id::text from atum.assistants
  where owner_principal=current_setting('f.owner')::uuid and principal=current_setting('f.agent')::uuid),true);
select atum_private.canonical_room_record(current_setting('f.owner')::uuid,null,
  current_setting('f.agent')::uuid,'!warmup:test');
select set_config('w.owner_zone',(select name from pg_timezone_names
  where extract(hour from clock_timestamp() at time zone name)::integer between 10 and 18
  order by (name like 'Etc/%') desc,name limit 1),true);
select atum.owner_time_zone_report(current_setting('f.owner')::uuid,current_setting('w.owner_zone'));
update atum_private.agent_sweep_policy set mode='off',managed_call_ceiling_micro_protons=100,
  google_call_ceiling_micro_protons=200;
update atum.cloud_trial_offers set compute_seconds=1800 where version=161;
update ledger.cloud_trial_grants set compute_total=20000 where owner=current_setting('f.owner')::uuid;

update atum.assistants set created_at=(select warmup_cutover_at from atum_private.agent_sweep_policy)-interval '1 day'
  where id=current_setting('w.assistant')::uuid;
update atum_private.agent_sweep_state set warmup_anchor_at=null,warmup_next_index=null,warmup_next_due_at=null
  where agent=current_setting('f.agent')::uuid;
select atum_private.agent_sweep_ensure_v11(current_setting('f.owner')::uuid,current_setting('w.assistant')::uuid);
select ok((select warmup_anchor_at is null and warmup_next_index is null
  from atum_private.agent_sweep_state where agent=current_setting('f.agent')::uuid),
  'agents that predate 0328 are not enrolled retroactively');

-- Exact server schedule and quiet deferral.
select is(atum_private.agent_sweep_warmup_due('2026-10-27 10:00+00',1,'UTC'),
  '2026-10-27 10:05+00'::timestamptz,'nudge one is anchor plus five minutes');
select is(atum_private.agent_sweep_warmup_due('2026-10-27 10:00+00',2,'UTC'),
  '2026-10-27 10:15+00'::timestamptz,'nudge two is anchor plus fifteen minutes');
select is(atum_private.agent_sweep_warmup_due('2026-10-27 10:00+00',3,'UTC'),
  '2026-10-27 10:35+00'::timestamptz,'nudge three is anchor plus thirty-five minutes');
select is(atum_private.agent_sweep_warmup_due('2026-10-27 10:00+00',4,'UTC'),
  '2026-10-27 11:00+00'::timestamptz,'nudge four is anchor plus sixty minutes');
select is(atum_private.agent_sweep_warmup_due('2026-10-27 20:58+00',1,'UTC'),
  '2026-10-28 08:00+00'::timestamptz,'a quiet-hours nudge waits for the window to open');
select is(atum_private.agent_sweep_warmup_due('2026-10-27 20:58+00',2,'UTC'),
  '2026-10-28 08:10+00'::timestamptz,'the second nudge keeps its ten-minute gap after deferral');
select is(atum_private.agent_sweep_warmup_due('2026-10-27 20:58+00',3,'UTC'),
  '2026-10-28 08:30+00'::timestamptz,'the third nudge keeps its twenty-minute gap after deferral');
select is(atum_private.agent_sweep_warmup_due('2026-10-27 20:58+00',4,'UTC'),
  '2026-10-28 08:55+00'::timestamptz,'the fourth nudge keeps its twenty-five-minute gap after deferral');

-- Day-one doubling, day-two linear taper, then the exact baseline.
select is((select source_interval_ms::text||':'||source_checks||':'||model_attempts
  from atum_private.agent_sweep_effective_limits('2026-10-27 00:00+00','2026-10-27 02:00+00')),
  '3600000:24:16','day one halves the interval and scales both daily caps');
select is((select source_interval_ms from atum_private.agent_sweep_effective_limits(
  '2026-10-27 00:00+00','2026-10-28 06:00+00')),4500000,
  'day two is 75 minutes at anchor plus thirty hours');
select is((select source_interval_ms from atum_private.agent_sweep_effective_limits(
  '2026-10-27 00:00+00','2026-10-28 12:00+00')),5400000,
  'day two is 90 minutes at its midpoint');
select is((select source_interval_ms from atum_private.agent_sweep_effective_limits(
  '2026-10-27 00:00+00','2026-10-28 18:00+00')),6300000,
  'day two is 105 minutes at anchor plus forty-two hours');
select is((select source_interval_ms::text||':'||source_checks||':'||model_attempts
  from atum_private.agent_sweep_effective_limits('2026-10-27 00:00+00','2026-10-29 00:00+00')),
  '7200000:12:8','the baseline applies exactly at forty-eight hours');
select is((select source_interval_ms::text||':'||source_checks||':'||model_attempts
  from atum_private.agent_sweep_effective_limits(null,'2026-10-27 00:00+00')),
  '7200000:12:8','unanchored old agents retain the baseline');

-- Make the fixture agent a post-cutover canary without changing the creation-anchor rule itself.
update atum_private.agent_sweep_state set warmup_anchor_at=clock_timestamp()-interval '5 minutes 1 second',
  warmup_next_index=1,warmup_next_due_at=clock_timestamp()-interval '1 second',
  next_due_at=clock_timestamp()+interval '2 hours' where agent=current_setting('f.agent')::uuid;
select set_config('w.off_claim',gen_random_uuid()::text,true);
select is(pg_temp.claim('atum.agent-sweep/1.1',current_setting('w.off_claim')::uuid)->>'reason','policy_off',
  'rollout policy off admits no warm-up occurrence');
select is((select count(*) from atum_private.cloud_occurrences where kind='warmup_nudge'),0::bigint,
  'policy off creates no nudge row');
update atum_private.agent_sweep_policy set mode='all';
select is(pg_temp.claim('atum.agent-sweep/1',gen_random_uuid())->>'reason','not_due',
  'a frozen v1 client ignores pending warm-up work and remains safe');
select is(atum.matrix_agent_sweep_setting_mutate(current_setting('f.owner')::uuid,
  current_setting('w.assistant')::uuid,jsonb_build_object('profile','atum.agent-sweep-setting/1',
    'requestId',gen_random_uuid(),'expectedRevision',1,'enabled',false))->>'enabled','false',
  'the owner off switch disables warm-up state through the existing setting API');
select is(pg_temp.claim('atum.agent-sweep/1.1',gen_random_uuid())->>'reason','disabled',
  'the owner off switch admits no nudge');
select atum.matrix_agent_sweep_setting_mutate(current_setting('f.owner')::uuid,
  current_setting('w.assistant')::uuid,jsonb_build_object('profile','atum.agent-sweep-setting/1',
    'requestId',gen_random_uuid(),'expectedRevision',2,'enabled',true));
update atum_private.agent_sweep_state set warmup_next_due_at=clock_timestamp()-interval '1 second',
  next_due_at=clock_timestamp()+interval '2 hours' where agent=current_setting('f.agent')::uuid;

-- One nudge is claimed, funded for the ordinary 30-minute slice, and admitted exactly once.
select set_config('w.claim1',gen_random_uuid()::text,true);
create temporary table warm_claim on commit drop as
  select pg_temp.claim('atum.agent-sweep/1.1',current_setting('w.claim1')::uuid) r;
select is((select (r->>'occurrenceKind')||':'||(r->>'warmupNudgeIndex') from warm_claim),
  'warmup_nudge:1','v1.1 claims expose the server-derived kind and nudge index');
select is((select r->>'effectiveDueAt' from warm_claim),(select occurrence_at_ms::text
  from atum_private.cloud_occurrences where id=(select (r->>'occurrenceId')::uuid from warm_claim)),
  'claim effectiveDueAt is the durable occurrence due instant');
select is(pg_temp.claim('atum.agent-sweep/1.1',current_setting('w.claim1')::uuid)->>'occurrenceId',
  (select r->>'occurrenceId' from warm_claim),'the same claim request replays the same nudge');
select is((select count(*) from atum_private.cloud_occurrences where agent=current_setting('f.agent')::uuid
  and kind='warmup_nudge' and sweep_warmup_index=1),1::bigint,'one index creates one occurrence');
create temporary table warm_take on commit drop as select pg_temp.take_work() r;
create temporary table warm_dispatch on commit drop as
  select pg_temp.dispatch((select (r->>'occurrenceId')::uuid from warm_claim)) r;
select is((select r#>>'{authorization,budget,computeSeconds}' from warm_dispatch),'1800',
  'a warm-up nudge receives the existing funded thirty-minute turn slice');
update atum_private.agent_sweep_state set offers_used=2 where agent=current_setting('f.agent')::uuid;
select set_config('w.outbox1',gen_random_uuid()::text,true);
select pg_temp.stage_offer((select (r->>'occurrenceId')::uuid from warm_claim),
  (select (r#>>'{item,seq}')::bigint from warm_take),current_setting('w.outbox1')::uuid,repeat('1',64));
create temporary table warm_settle on commit drop as select pg_temp.settle_offer(
  (select (r->>'occurrenceId')::uuid from warm_claim),(select (r#>>'{item,seq}')::bigint from warm_take),
  current_setting('w.outbox1')::uuid,repeat('1',64),'[]'::jsonb,repeat('2',64)) r;
select is((select (r->>'disposition')||':'||(r#>>'{publication,state}') from warm_settle),'offer:admitted',
  'a nudge publishes without fresh findings even after the ordinary offer cap is full');
select is((select offers_used::text||':'||warmup_next_index from atum_private.agent_sweep_state
  where agent=current_setting('f.agent')::uuid),'2:2','a nudge alone is exempt from the nonurgent offer cap');
select is(pg_temp.settle_offer((select (r->>'occurrenceId')::uuid from warm_claim),
  (select (r#>>'{item,seq}')::bigint from warm_take),current_setting('w.outbox1')::uuid,
  repeat('1',64),'[]'::jsonb,repeat('2',64))::text,(select r::text from warm_settle),
  'identical nudge settlement replays exactly');

-- A normal sweep still obeys the ordinary offer cap.
update atum_private.agent_sweep_state set warmup_next_due_at=clock_timestamp()+interval '1 hour',
  next_due_at=clock_timestamp()-interval '1 second' where agent=current_setting('f.agent')::uuid;
create temporary table normal_claim on commit drop as
  select pg_temp.claim('atum.agent-sweep/1.1',gen_random_uuid()) r;
select is((select r->>'occurrenceKind' from normal_claim),'followup_sweep',
  'the same v1.1 claim API distinguishes a normal sweep');
create temporary table normal_take on commit drop as select pg_temp.take_work() r;
create temporary table normal_dispatch on commit drop as
  select pg_temp.dispatch((select (r->>'occurrenceId')::uuid from normal_claim)) r;
select set_config('w.outbox2',gen_random_uuid()::text,true);
select pg_temp.stage_offer((select (r->>'occurrenceId')::uuid from normal_claim),
  (select (r#>>'{item,seq}')::bigint from normal_take),current_setting('w.outbox2')::uuid,repeat('3',64));
select is(pg_temp.settle_offer((select (r->>'occurrenceId')::uuid from normal_claim),
  (select (r#>>'{item,seq}')::bigint from normal_take),current_setting('w.outbox2')::uuid,
  repeat('3',64),jsonb_build_array(repeat('4',64)),repeat('5',64))->>'disposition','silent',
  'ordinary offers remain capped while nudge offers are exempt');

-- Funding exhaustion never consumes or advances the next nudge.
update atum_private.agent_sweep_state set warmup_anchor_at=clock_timestamp()-interval '15 minutes 1 second',
  warmup_next_index=2,warmup_next_due_at=clock_timestamp()-interval '1 second',
  next_due_at=clock_timestamp()+interval '1 hour' where agent=current_setting('f.agent')::uuid;
create temporary table unfunded_claim on commit drop as
  select pg_temp.claim('atum.agent-sweep/1.1',gen_random_uuid()) r;
create temporary table unfunded_take on commit drop as select pg_temp.take_work() r;
select set_config('test.wallet_exhaustion_hold',(ledger.hold(current_setting('f.owner')::uuid,
  (ledger._balances(current_setting('f.owner')::uuid)->>'available')::bigint,'usage','warmup-exhaustion')->>'hold'),true);
select ok(pg_temp.dispatch((select (r->>'occurrenceId')::uuid from unfunded_claim))->>'reason'
    in ('unfunded','entitlement_required','cap_exhausted'),
  'funding exhaustion defers a nudge without unbounded work');
select is((select warmup_next_index from atum_private.agent_sweep_state
  where agent=current_setting('f.agent')::uuid),2::smallint,
  'an unfunded nudge keeps its exactly-once index pending');

-- Release returns an unusable nudge claim: two short retries, then a recorded terminal none.
select ledger.release(current_setting('test.wallet_exhaustion_hold')::uuid,'warmup-wallet-restored');
update atum_private.agent_sweep_state set warmup_anchor_at=clock_timestamp()-interval '15 minutes 1 second',
  warmup_next_index=2,warmup_next_due_at=clock_timestamp()-interval '1 second',
  next_due_at=clock_timestamp()+interval '2 hours',warmup_release_count=0
  where agent=current_setting('f.agent')::uuid;
create temporary table release_claim1 on commit drop as
  select pg_temp.claim('atum.agent-sweep/1.1',gen_random_uuid()) r;
select is((select r->>'warmupNudgeIndex' from release_claim1),'2',
  'a released nudge keeps the same server-derived index for its retry');
create temporary table release_first on commit drop as
  select pg_temp.release((select (r->>'occurrenceId')::uuid from release_claim1)) r;
select is((select (r->>'decision')||':'||(r->>'releaseCount') from release_first),'released:1',
  'the first release returns the claim unconsumed and starts one retry');
select is((select warmup_release_count::text||':'||warmup_next_index::text
  from atum_private.agent_sweep_state where agent=current_setting('f.agent')::uuid),'1:2',
  'the first release counts once without advancing the index');
select is((select (r->>'retryAt')::bigint>=floor(extract(epoch from clock_timestamp())*1000)::bigint
  from release_first),true,'the release retry is scheduled in the future');
select is((select state||':'||skip_reason from atum_private.cloud_occurrences
  where id=(select (r->>'occurrenceId')::uuid from release_claim1)),'skipped:released',
  'a released claim is a recorded unconsumed skip');
select is(pg_temp.release((select (r->>'occurrenceId')::uuid from release_claim1))::text,
  (select r::text from release_first),'a release replay returns the same durable response');
select is((select warmup_release_count from atum_private.agent_sweep_state
  where agent=current_setting('f.agent')::uuid),1::smallint,
  'a release replay does not consume the retry bound');
create temporary table release_count on commit drop as
  select count(*) n from atum_private.cloud_occurrences where agent=current_setting('f.agent')::uuid
    and kind='warmup_nudge';
select is((select count(*) from atum_private.cloud_occurrences where agent=current_setting('f.agent')::uuid
  and kind='warmup_nudge'),(select n from release_count),
  'a release replay creates no second occurrence');
select is((select count(*) from atum_private.cloud_occurrences
  where id=(select (r->>'occurrenceId')::uuid from release_claim1) and published_event is not null),0::bigint,
  'a release never publishes');
update atum_private.agent_sweep_state set warmup_next_due_at=clock_timestamp()-interval '1 second'
  where agent=current_setting('f.agent')::uuid;
create temporary table release_claim2 on commit drop as
  select pg_temp.claim('atum.agent-sweep/1.1',gen_random_uuid()) r;
create temporary table release_take2 on commit drop as select pg_temp.take_work() r;
create temporary table release_dispatch2 on commit drop as
  select pg_temp.dispatch((select (r->>'occurrenceId')::uuid from release_claim2)) r;
select is((select r->>'decision' from release_dispatch2),'dispatched',
  'a released nudge is retried and dispatched normally');
create temporary table release_before on commit drop as
  select agent,checks_used,checks_held,models_used,models_held,model_micro_protons_used,
    model_micro_protons_held from atum_private.agent_sweep_state
  where agent=current_setting('f.agent')::uuid;
create temporary table release_second on commit drop as
  select pg_temp.release((select (r->>'occurrenceId')::uuid from release_claim2),
    jsonb_build_object('computeSeconds',121,'modelAttempts',1,'inputTokens',2000,
      'outputTokens',20,'modelMicroProtons',100)) r;
select is((select (r->>'decision')||':'||(r->>'releaseCount') from release_second),'released:2',
  'the second release starts the final retry');
select is((select (s.models_used-b.models_used)::text||':'||
    (s.model_micro_protons_used-b.model_micro_protons_used)::text
  from atum_private.agent_sweep_state s join release_before b using(agent)
  where s.agent=current_setting('f.agent')::uuid),'1:100',
  'a dispatched release charges only the metered attempt and protons');
select is((select checks_held::text||':'||models_held::text||':'||model_micro_protons_held::text
  from atum_private.agent_sweep_state where agent=current_setting('f.agent')::uuid),'0:0:0',
  'a dispatched release refunds every held budget');
update atum_private.agent_sweep_state set warmup_next_due_at=clock_timestamp()-interval '1 second'
  where agent=current_setting('f.agent')::uuid;
create temporary table release_claim3 on commit drop as
  select pg_temp.claim('atum.agent-sweep/1.1',gen_random_uuid()) r;
create temporary table release_take3 on commit drop as select pg_temp.take_work() r;
create temporary table release_dispatch3 on commit drop as
  select pg_temp.dispatch((select (r->>'occurrenceId')::uuid from release_claim3)) r;
select is(pg_temp.release_err((select (r->>'occurrenceId')::uuid from release_claim3),
    jsonb_build_object('computeSeconds',1,'modelAttempts',1,'inputTokens',1,'outputTokens',1,
      'modelMicroProtons',101)),'P0001:matrix_invalid:invalid',
  'a release cannot charge more than the server minted for the turn');
select is((select state||':'||warmup_release_count::text from atum_private.cloud_occurrences o
  join atum_private.agent_sweep_state s on s.agent=o.agent
  where o.id=(select (r->>'occurrenceId')::uuid from release_claim3)),'dispatched:2',
  'a refused over-bound release changes nothing');
create temporary table release_third on commit drop as
  select pg_temp.release((select (r->>'occurrenceId')::uuid from release_claim3)) r;
select is((select r->>'decision' from release_third),'retired',
  'the release after the retry bound retires the nudge');
select is((select (r->>'releaseCount')||':'||(r->>'disposition')||':'||(r#>>'{publication,state}')
  from release_third),'2:none:none','a retired nudge is never an offer');
select is((select state||':'||sweep_terminal_disposition||':'||outcome
  from atum_private.cloud_occurrences where id=(select (r->>'occurrenceId')::uuid from release_claim3)),
  'completed:none:uncertain','a retired nudge is recorded as a terminal none');
select is((select warmup_next_index::text||':'||warmup_release_count::text
  from atum_private.agent_sweep_state where agent=current_setting('f.agent')::uuid),'3:0',
  'retirement advances the index and clears the retry bound');
select is(pg_temp.release((select (r->>'occurrenceId')::uuid from release_claim3))::text,
  (select r::text from release_third),'a retirement replay is exact');
select is((select count(*) from atum_private.cloud_occurrences where agent=current_setting('f.agent')::uuid
  and kind='warmup_nudge' and sweep_warmup_index=3),0::bigint,
  'a retired nudge cannot loop into the next slot');
select is(pg_temp.release_err((select (r->>'occurrenceId')::uuid from warm_claim)),
  'P0001:matrix_denied:stale_authority','a settled nudge claim cannot be released');
update atum_private.agent_sweep_state set warmup_next_due_at=clock_timestamp()+interval '1 hour',
  next_due_at=clock_timestamp()-interval '1 second' where agent=current_setting('f.agent')::uuid;
create temporary table normal_release_claim on commit drop as
  select pg_temp.claim('atum.agent-sweep/1.1',gen_random_uuid()) r;
select is((select r->>'occurrenceKind' from normal_release_claim),'followup_sweep',
  'a normal sweep claim is not releasable');
select is(pg_temp.release_err((select (r->>'occurrenceId')::uuid from normal_release_claim)),
  'P0001:matrix_invalid:invalid','release is a nudge-only operation');
select is((select count(*) from atum_private.cloud_occurrences where agent=current_setting('f.agent')::uuid
  and kind='warmup_nudge' and sweep_terminal_disposition='offer'),1::bigint,
  'release adds no publication and the one admitted nudge offer stays exact');

-- The 48-hour cut-off is hard: a late zone, a re-enablement and an offline device never fire a nudge.
update atum_private.cloud_agent_queue set state='dropped',terminal_reason='test_reset'
  where agent_principal=current_setting('f.agent')::uuid and state in ('queued','waiting_device','taken');
update atum_private.cloud_occurrences set state='skipped',skip_reason='missed',lease_token=null,
  expires_at=least(expires_at,clock_timestamp())
  where agent=current_setting('f.agent')::uuid and kind in ('followup_sweep','warmup_nudge')
    and state in ('claimed','dispatched');
update atum_private.agent_sweep_state set active_occurrence=null,checks_held=0,models_held=0,
  model_micro_protons_held=0,warmup_anchor_at=clock_timestamp()-interval '5 days',
  warmup_next_index=2,warmup_next_due_at=clock_timestamp()-interval '4 days',
  next_due_at=clock_timestamp()-interval '1 second'
  where agent=current_setting('f.agent')::uuid;
update atum_private.owner_time_zones set zone=case when zone='UTC' then 'Asia/Tokyo' else 'UTC' end
  where owner=current_setting('f.owner')::uuid;
select is((select warmup_next_index::text||':'||coalesce(warmup_next_due_at::text,'null')
  from atum_private.agent_sweep_state where agent=current_setting('f.agent')::uuid),'5:null',
  'a zone change after forty-eight hours retires the remaining nudges');
update atum_private.agent_sweep_state set next_due_at=clock_timestamp()-interval '1 second'
  where agent=current_setting('f.agent')::uuid;
create temporary table late_zone_claim on commit drop as
  select pg_temp.claim('atum.agent-sweep/1.1',gen_random_uuid()) r;
select is((select r->>'occurrenceKind' from late_zone_claim),'followup_sweep',
  'a late zone change falls through to the normal sweep');
select is((select count(*) from atum_private.cloud_occurrences
  where id=(select (r->>'occurrenceId')::uuid from late_zone_claim) and kind='warmup_nudge'),0::bigint,
  'a late zone change creates no nudge occurrence');

update atum_private.cloud_agent_queue set state='dropped',terminal_reason='test_reset'
  where agent_principal=current_setting('f.agent')::uuid and state in ('queued','waiting_device','taken');
update atum_private.cloud_occurrences set state='skipped',skip_reason='missed',lease_token=null,
  expires_at=least(expires_at,clock_timestamp())
  where id=(select (r->>'occurrenceId')::uuid from late_zone_claim);
update atum_private.agent_sweep_state set active_occurrence=null,checks_held=0,models_held=0,
  model_micro_protons_held=0,warmup_anchor_at=clock_timestamp()-interval '4 days',
  warmup_next_index=3,warmup_next_due_at=clock_timestamp()-interval '3 days',
  next_due_at=clock_timestamp()+interval '2 hours' where agent=current_setting('f.agent')::uuid;
select atum.matrix_agent_sweep_setting_mutate(current_setting('f.owner')::uuid,
  current_setting('w.assistant')::uuid,jsonb_build_object('profile','atum.agent-sweep-setting/1',
    'requestId',gen_random_uuid(),'expectedRevision',(select settings_revision
      from atum_private.agent_sweep_state where agent=current_setting('f.agent')::uuid),'enabled',false));
select atum.matrix_agent_sweep_setting_mutate(current_setting('f.owner')::uuid,
  current_setting('w.assistant')::uuid,jsonb_build_object('profile','atum.agent-sweep-setting/1',
    'requestId',gen_random_uuid(),'expectedRevision',(select settings_revision
      from atum_private.agent_sweep_state where agent=current_setting('f.agent')::uuid),'enabled',true));
select is((select warmup_next_index::text||':'||coalesce(warmup_next_due_at::text,'null')
  from atum_private.agent_sweep_state where agent=current_setting('f.agent')::uuid),'5:null',
  're-enabling after forty-eight hours retires the remaining nudges');
update atum_private.agent_sweep_state set next_due_at=clock_timestamp()-interval '1 second'
  where agent=current_setting('f.agent')::uuid;
create temporary table reenable_claim on commit drop as
  select pg_temp.claim('atum.agent-sweep/1.1',gen_random_uuid()) r;
select is((select r->>'occurrenceKind' from reenable_claim),'followup_sweep',
  'a long-dormant re-enablement falls straight through to the normal sweep');
select is((select count(*) from atum_private.cloud_occurrences
  where id=(select (r->>'occurrenceId')::uuid from reenable_claim) and kind='warmup_nudge'),0::bigint,
  'a long-dormant re-enablement creates no nudge occurrence');

update atum_private.cloud_agent_queue set state='dropped',terminal_reason='test_reset'
  where agent_principal=current_setting('f.agent')::uuid and state in ('queued','waiting_device','taken');
update atum_private.cloud_occurrences set state='skipped',skip_reason='missed',lease_token=null,
  expires_at=least(expires_at,clock_timestamp())
  where id=(select (r->>'occurrenceId')::uuid from reenable_claim);
update atum_private.agent_sweep_state set active_occurrence=null,checks_held=0,models_held=0,
  model_micro_protons_held=0,warmup_anchor_at=clock_timestamp()-interval '3 days',
  warmup_next_index=1,warmup_next_due_at=clock_timestamp()-interval '3 days',
  next_due_at=clock_timestamp()-interval '1 second' where agent=current_setting('f.agent')::uuid;
create temporary table offline_claim on commit drop as
  select pg_temp.claim('atum.agent-sweep/1.1',gen_random_uuid()) r;
select is((select r->>'occurrenceKind' from offline_claim),'followup_sweep',
  'a device returning after forty-eight hours falls through to the normal sweep');
select is((select warmup_next_index::text||':'||coalesce(warmup_next_due_at::text,'null')
  from atum_private.agent_sweep_state where agent=current_setting('f.agent')::uuid),'5:null',
  'the first claim after forty-eight hours retires the warm-up');
select is((select kind from atum_private.cloud_occurrences
  where id=(select (r->>'occurrenceId')::uuid from offline_claim)),'followup_sweep',
  'an offline first claim records only a normal occurrence');

-- Real post-cutover assistant creation receives the durable creation anchor; no first-run timestamp is invented.
select set_config('w.new_agent',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('w.new_agent')::uuid,'agent');
insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user,app_id)
  values(current_setting('f.owner')::uuid,current_setting('w.new_agent')::uuid,'https://warmup-new.test/',
    'warmup-new','@warmup-new:test',null);
insert into atum.assistants(owner_principal,principal,identity_id,display_name,is_default)
  values(current_setting('f.owner')::uuid,current_setting('w.new_agent')::uuid,gen_random_uuid(),'Warmup New',false);
select ok((select s.warmup_anchor_at=a.created_at and s.warmup_next_index=1
  from atum_private.agent_sweep_state s join atum.assistants a on a.id=s.assistant
  where s.agent=current_setting('w.new_agent')::uuid),
  'a post-0328 personal assistant anchors warm-up to its durable creation timestamp');
select is((select count(*) from atum_private.agent_routines where agent=current_setting('w.new_agent')::uuid),
  0::bigint,'warm-up scheduling creates no hidden user routine');

-- 0434 real claim -> dispatch -> expiry-release, including an agent without dialogue.
update atum_private.cloud_agent_queue set state='dropped',terminal_reason='test_reset'
 where agent_principal=current_setting('f.agent')::uuid and state in ('queued','waiting_device','taken');
update atum_private.cloud_occurrences set state='skipped',skip_reason='missed',lease_token=null
 where agent=current_setting('f.agent')::uuid and state in ('claimed','dispatched');
-- Reporting a new zone can rewrite the nudge due time from its anchor. Restore the zone
-- before resetting the schedule, then use a due time later than the previous fixture slots.
select atum.owner_time_zone_report(current_setting('f.owner')::uuid,current_setting('w.owner_zone'));
update atum_private.agent_sweep_state set active_occurrence=null,checks_held=0,models_held=0,
 checks_used=0,models_used=0,model_micro_protons_held=0,model_micro_protons_used=0,
 warmup_anchor_at=clock_timestamp()-interval '5 minutes 2 seconds',warmup_next_index=1,
 warmup_release_count=0,warmup_next_due_at=clock_timestamp(),
 next_due_at=clock_timestamp()+interval '2 hours' where agent=current_setting('f.agent')::uuid;
create or replace function pg_temp.activity() returns jsonb language sql as $a$
 select jsonb_build_object('lastOwnerEvent',null,'lastDialogueAt',null,
 'busy',false,'pendingWork',false,'pendingApproval',false,'typing',false)
$a$;
create temporary table fresh_claim as select pg_temp.claim('atum.agent-sweep/1.1',gen_random_uuid()) r;
select is((select r->>'warmupNudgeIndex' from fresh_claim),'1','first nudge claims at five minutes without prior dialogue');
select pg_temp.take_work();
create temporary table fresh_dispatch as select pg_temp.dispatch((select (r->>'occurrenceId')::uuid from fresh_claim)) r;
select is((select r->>'decision' from fresh_dispatch),'dispatched','first nudge dispatches without a ten-minute phantom dialogue gate');
update atum_private.cloud_occurrences set expires_at=clock_timestamp()-interval '1 second'
 where id=(select (r->>'occurrenceId')::uuid from fresh_claim);
select ok(atum_private.agent_sweep_recover_expired(current_setting('f.agent')::uuid),'expired nudge invokes bounded release recovery');
select is((select sweep_release_result->>'profile' from atum_private.cloud_occurrences
 where id=(select (r->>'occurrenceId')::uuid from fresh_claim)),'atum.agent-sweep/1.1','expiry preserves the negotiated release envelope');
select is((select warmup_next_index::text||':'||warmup_release_count::text from atum_private.agent_sweep_state
 where agent=current_setting('f.agent')::uuid),'1:1','expiry retries the current nudge exactly once');
select is((select count(*) from atum_private.cloud_occurrences where id=(select (r->>'occurrenceId')::uuid from fresh_claim)
 and published_event is not null),0::bigint,'expiry release publishes nothing');
select is((select outcome from atum_private.agent_sweep_health where agent=current_setting('f.agent')::uuid),
 'released','health reports a released occurrence as released');

-- Exercise every successful nudge transition on the real cloud path. Advance agent age
-- (not wall-clock waits) so each server offset is due; leave the index server-owned.
create function pg_temp.warmup_timeline(p_late boolean default false) returns text language plpgsql as $timeline$
declare c jsonb; t jsonb; d jsonb; r jsonb; outbox uuid; idx integer;
 offsets integer[]:=array[300,900,2100,3600];
 base_at timestamptz:=date_trunc('milliseconds',transaction_timestamp())-interval '20 seconds';
 late_anchor timestamptz:=date_trunc('milliseconds',transaction_timestamp())-interval '26 hours';
 due_at timestamptz; prev_due_ms bigint; cur_due_ms bigint;
begin
 -- Give simulated on-time nudges distinct ordered overdue milliseconds before the
 -- near-now fixture slots, and give late readiness one fixed 26h anchor so server
 -- settlement advances each distinct overdue due instant (+5/+15/+35/+60m).
 update atum_private.agent_sweep_state set warmup_release_count=0,warmup_next_index=1,
   warmup_anchor_at=case when p_late then late_anchor else base_at+interval '1 millisecond'-make_interval(secs=>offsets[1]) end,
   warmup_next_due_at=case when p_late then atum_private.agent_sweep_warmup_due(late_anchor,1,current_setting('w.owner_zone'))
     else base_at+interval '1 millisecond' end,
   next_due_at=clock_timestamp()+interval '2 hours',
   active_occurrence=null,checks_held=0,checks_used=0,models_held=0,models_used=0,
   model_micro_protons_held=0,model_micro_protons_used=0
   where agent=current_setting('f.agent')::uuid;
 delete from atum_private.agent_sweep_findings where agent=current_setting('f.agent')::uuid;
 for idx in 1..4 loop
   if not p_late then
     due_at:=base_at+idx*interval '1 millisecond';
     update atum_private.agent_sweep_state set warmup_anchor_at=due_at-make_interval(secs=>offsets[idx]),
       warmup_next_due_at=due_at,next_due_at=clock_timestamp()+interval '2 hours'
       where agent=current_setting('f.agent')::uuid;
   end if;
   c:=pg_temp.claim('atum.agent-sweep/1.1',gen_random_uuid());
   if (c->>'warmupNudgeIndex')::integer is distinct from idx then return 'claim:'||idx||':'||c::text; end if;
   cur_due_ms:=(c->>'effectiveDueAt')::bigint;
   if cur_due_ms is null or (prev_due_ms is not null and cur_due_ms<=prev_due_ms)
     then return 'order:'||idx||':'||coalesce(prev_due_ms::text,'null')||':'||coalesce(cur_due_ms::text,'null'); end if;
   prev_due_ms:=cur_due_ms;
   t:=pg_temp.take_work(); d:=pg_temp.dispatch((c->>'occurrenceId')::uuid);
   if d->>'decision' is distinct from 'dispatched' then return 'dispatch:'||idx||':'||d::text; end if;
   outbox:=gen_random_uuid();
   perform pg_temp.stage_offer((c->>'occurrenceId')::uuid,(t#>>'{item,seq}')::bigint,outbox,repeat('a',64));
   r:=pg_temp.settle_offer((c->>'occurrenceId')::uuid,(t#>>'{item,seq}')::bigint,outbox,repeat('a',64),'[]'::jsonb,repeat('b',64));
   if r->>'disposition' is distinct from 'offer' then return 'settle:'||idx||':'||r::text; end if;
   if (select warmup_next_index from atum_private.agent_sweep_state where agent=current_setting('f.agent')::uuid)<>idx+1
     then return 'advance:'||idx; end if;
 end loop;
 return '1,2,3,4:offered';
end $timeline$;
savepoint on_time_timeline;
select is(pg_temp.warmup_timeline(),'1,2,3,4:offered','cloud timeline claims, dispatches and settles all four nudges in order');
select is((select warmup_next_index from atum_private.agent_sweep_state where agent=current_setting('f.agent')::uuid),
 5::smallint,'successful fourth offer exhausts nudges');
select is((select source_interval_ms from atum_private.agent_sweep_effective_limits(clock_timestamp()-interval '12 hours',clock_timestamp())),
 3600000,'timeline day one retains double cadence');
select is((select source_interval_ms from atum_private.agent_sweep_effective_limits(clock_timestamp()-interval '36 hours',clock_timestamp())),
 5400000,'timeline day two tapers to ninety minutes');
select is((select source_interval_ms from atum_private.agent_sweep_effective_limits(clock_timestamp()-interval '48 hours',clock_timestamp())),
 7200000,'timeline cutoff restores baseline');
select is((select array_agg(distinct sweep_warmup_index order by sweep_warmup_index) from atum_private.cloud_occurrences
 where agent=current_setting('f.agent')::uuid and kind='warmup_nudge' and sweep_terminal_disposition='offer'),
 array[1,2,3,4]::smallint[],'timeline offers every warm-up index');

rollback to savepoint on_time_timeline;
-- A placement/session outage does not consume nudge one. At 26h the same
-- server-owned indexes still claim -> dispatch -> offer, including all later nudges.
select is(pg_temp.warmup_timeline(true),'1,2,3,4:offered',
 'late readiness at 26h dispatches nudge one and preserves all later nudges');
select is((select count(*) from atum_private.agent_sweep_findings
 where agent=current_setting('f.agent')::uuid),4::bigint,
 'late readiness creates exactly one finding per nudge index');

create or replace function pg_temp.activity() returns jsonb language sql as $a$
 select jsonb_build_object('lastOwnerEvent',null,'lastDialogueAt',
 floor(extract(epoch from transaction_timestamp()-interval '11 minutes')*1000)::bigint,
 'busy',false,'pendingWork',false,'pendingApproval',false,'typing',false)
$a$;

create function pg_temp.normal_timeline() returns text language plpgsql as $timeline$
declare c jsonb; t jsonb; d jsonb; r jsonb; age integer; before_settle timestamptz;
 expected_ms integer; actual_ms numeric;
begin
 -- Give each simulated age a distinct occurrence millisecond before the other
 -- near-now fixture slots. Production keys normal sweeps by the due instant.
 for age in select unnest(array[2,3,12,23,24,30,36,47,48]) loop
   update atum_private.agent_sweep_state set warmup_anchor_at=clock_timestamp()-make_interval(hours=>age),
     warmup_next_index=5,warmup_next_due_at=null,
     next_due_at=transaction_timestamp()-interval '30 seconds'+age*interval '1 millisecond',
     checks_used=0,models_used=0,model_micro_protons_used=0
     where agent=current_setting('f.agent')::uuid;
   c:=pg_temp.claim('atum.agent-sweep/1.1',gen_random_uuid());
   if c->>'occurrenceKind' is distinct from 'followup_sweep' then return 'claim:'||age||':'||c::text;end if;
   t:=pg_temp.take_work();d:=pg_temp.dispatch((c->>'occurrenceId')::uuid);
   if d->>'decision' is distinct from 'dispatched' then return 'dispatch:'||age||':'||d::text;end if;
   before_settle:=clock_timestamp();
   r:=pg_temp.sweep(jsonb_build_object('profile','atum.agent-sweep/1.1','operation','settle',
     'occurrenceId',c->>'occurrenceId','leaseToken',(select fl.r->>'leaseToken' from fl),
     'resultFingerprint',repeat('e',64),
     'usage',jsonb_build_object('computeSeconds',1,'modelAttempts',0,'inputTokens',0,'outputTokens',0,'modelMicroProtons',0),
     'scan',jsonb_build_object('digest',repeat('d',64),'watermarks',jsonb_build_object('googleMail',null,'googleCalendar',null,'atumChats',null,'conversation',null,'memory',null),
       'sources',jsonb_build_array(jsonb_build_object('source','conversation','status','ok'))),
     'ownerEventWatermark',pg_temp.activity()->'lastOwnerEvent',
     'commit',jsonb_build_object('kind','cloud','queueSeq',(t#>>'{item,seq}')::bigint,
       'expectedHomeGeneration',coalesce((select generation from atum_private.cloud_agent_home
         where agent_principal=current_setting('f.agent')::uuid),0)),
     'outcome','answered','disposition','silent','findingHashes','[]'::jsonb,'outbox',null));
   if r->>'disposition' is distinct from 'silent' then return 'settle:'||age||':'||r::text;end if;
   if age<48 then
     expected_ms:=case when age<24 then 3600000 else 3600000+(age-24)*150000 end;
     select extract(epoch from(next_due_at-before_settle))*1000 into actual_ms
       from atum_private.agent_sweep_state where agent=current_setting('f.agent')::uuid;
     if abs(actual_ms-expected_ms)>1000 then return 'cadence:'||age||':'||actual_ms;end if;
   elsif abs(extract(epoch from ((select next_due_at from atum_private.agent_sweep_state
       where agent=current_setting('f.agent')::uuid)-atum_private.agent_sweep_next_boundary(
       current_setting('f.agent')::uuid,before_settle))))>1 then return 'cutoff:baseline';
   end if;
   if pg_temp.sweep(jsonb_build_object('profile','atum.agent-sweep/1.1','operation','claim',
       'requestId',gen_random_uuid(),'leaseToken',(select fl.r->>'leaseToken' from fl),'activity',pg_temp.activity()))->>'decision'
       is distinct from 'defer' then return 'duplicate:'||age;end if;
 end loop;
 return 'day1:60m;day2:60-120m;48h:baseline;no-duplicates';
end $timeline$;
select is(pg_temp.normal_timeline(),'day1:60m;day2:60-120m;48h:baseline;no-duplicates',
 'real normal claim/take/dispatch/settle path samples both days, cutoff and immediate duplicate suppression');
select is((select warmup_next_index from atum_private.agent_sweep_state where agent=current_setting('f.agent')::uuid),
 5::smallint,'normal two-day work never restarts warm-up');
select is((select count(*) from atum_private.cloud_occurrences where agent=current_setting('f.agent')::uuid
 and kind='warmup_nudge' and state in ('claimed','dispatched')),0::bigint,'no warm-up claim remains active after timeline');
select is((select models_used from atum_private.agent_sweep_state where agent=current_setting('f.agent')::uuid),
 0,'silent normal settlements make zero model attempts');
select is((select count(*) from atum_private.cloud_agent_queue where agent_principal=current_setting('f.agent')::uuid
 and state='taken'),0::bigint,'every timeline queue item terminates');

-- Preserve model-cap refusal as a cap, rather than falsely reporting owner revocation.
update atum_private.agent_sweep_state set warmup_next_due_at=null,
 next_due_at=date_trunc('milliseconds',transaction_timestamp())-interval '10 seconds',
 models_used=16,models_held=0 where agent=current_setting('f.agent')::uuid;

create temporary table cap_claim as select pg_temp.claim('atum.agent-sweep/1.1',gen_random_uuid()) r;
select pg_temp.take_work();
select is(pg_temp.dispatch((select (r->>'occurrenceId')::uuid from cap_claim))->>'reason','cap_exhausted',
 'model cap still refuses model admission');
select is((select skip_reason from atum_private.cloud_occurrences where id=(select (r->>'occurrenceId')::uuid from cap_claim)),
 'cap_exhausted','cap refusal is durably distinct from revoked');
select is((select outcome||':'||cause from atum_private.agent_sweep_health where agent=current_setting('f.agent')::uuid),
 'cap_exhausted:cap_exhausted','health reports cap refusal with its cause');

select * from finish();
rollback;
