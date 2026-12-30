begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(13);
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
  select atum_private.agent_sweep_claim_v11(
    current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
    current_setting('s.assistant')::uuid,current_setting('f.executor')::uuid,'cloud',
    (select (r->>'leaseToken')::uuid from fl),clock_timestamp()+interval '2 minutes','{}'::jsonb,
    jsonb_build_object('profile','atum.agent-sweep/1.1','operation','claim','requestId',p_request,
      'leaseToken',(select r->>'leaseToken' from fl),'activity',pg_temp.activity(p_last_dialogue)),false)
$$;

create function pg_temp.clear_claim() returns void language plpgsql as $$
begin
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

-- A brand-new agent has no dialogue timestamp yet. That is inactivity, not perpetual activity.
create temporary table never_dialogued on commit drop as
  select pg_temp.claim_v1(gen_random_uuid()) r;
select is((select r->>'decision' from never_dialogued),'claimed',
  'a due agent with a canonical main room is claimable before its first dialogue');
select ok((select last_claimed_at is not null from atum_private.agent_sweep_state
  where agent=current_setting('f.agent')::uuid),'the first claim records durable progress');
select pg_temp.clear_claim();
update atum_private.agent_sweep_state set next_due_at=clock_timestamp()-interval '1 second'
  where agent=current_setting('f.agent')::uuid;
select is(pg_temp.claim_v1(gen_random_uuid(),
  floor(extract(epoch from clock_timestamp()-interval '5 minutes')*1000)::bigint)->>'reason','owner_active',
  'an actual recent dialogue retains the owner-activity fence');

-- Resolve room eligibility before interpreting nullable activity so a missing room has one honest
-- protocol reason. The controller rate-limits this as its explicit no_main_room skip log.
delete from atum_private.canonical_rooms
  where owner=current_setting('f.owner')::uuid and agent=current_setting('f.agent')::uuid;
update atum_private.agent_sweep_state set next_due_at=clock_timestamp()-interval '1 second'
  where agent=current_setting('f.agent')::uuid;
select is(pg_temp.claim_v1(gen_random_uuid())->>'reason','home_unavailable',
  'a missing canonical main room is reported explicitly before nullable dialogue activity');
select is((select count(*) from atum_private.cloud_occurrences
  where agent=current_setting('f.agent')::uuid and state in ('claimed','dispatched')),0::bigint,
  'a missing canonical main room creates no occurrence');
select atum_private.canonical_room_record(current_setting('f.owner')::uuid,null,
  current_setting('f.agent')::uuid,'!sweep-fairness:authority.test');

-- Judgment backoff suppresses repeated model judgment, not source polling. A due claim must reach
-- the controller, which performs the bounded source scan and skips the model when nothing changed.
update atum_private.agent_sweep_state set next_due_at=clock_timestamp()-interval '1 second',
  next_judgment_at=clock_timestamp()+interval '4 hours' where agent=current_setting('f.agent')::uuid;
create temporary table backoff_poll on commit drop as select pg_temp.claim_v1(gen_random_uuid(),
  floor(extract(epoch from clock_timestamp()-interval '11 minutes')*1000)::bigint) r;
select is((select r->>'decision' from backoff_poll),'claimed',
  'a future judgment time does not suppress a due source-poll claim');
select ok((select next_judgment_at>clock_timestamp() from atum_private.agent_sweep_state
  where agent=current_setting('f.agent')::uuid),'source polling preserves the model-judgment backoff');
select pg_temp.clear_claim();

-- The additive 1.1 warm-up path delegates to the same base claim and must inherit first-dialogue
-- fairness rather than losing every one of a new agent's four warm-up slots.
update atum_private.agent_sweep_state set
  warmup_anchor_at=clock_timestamp()-interval '6 minutes',warmup_next_index=1,
  warmup_next_due_at=clock_timestamp()-interval '1 minute',next_due_at=clock_timestamp()+interval '2 hours',
  next_judgment_at=clock_timestamp()+interval '4 hours' where agent=current_setting('f.agent')::uuid;
create temporary table warmup_first on commit drop as select pg_temp.claim_v11(gen_random_uuid()) r;
select is((select (r->>'decision')||':'||coalesce(r->>'occurrenceKind','') from warmup_first),
  'claimed:warmup_nudge','the first warm-up nudge is claimable before any dialogue');
select pg_temp.clear_claim();

-- Expired platform claims already recover authoritatively. The app/controller fix makes this call
-- happen again; 0339 must not weaken that coalescing, its budget fences or the next due boundary.
update atum_private.agent_sweep_state set warmup_next_index=5,warmup_next_due_at=null,
  next_due_at=clock_timestamp()-interval '1 second',next_judgment_at=null
  where agent=current_setting('f.agent')::uuid;
create temporary table stale_claim on commit drop as select pg_temp.claim_v1(gen_random_uuid(),
  floor(extract(epoch from clock_timestamp()-interval '11 minutes')*1000)::bigint) r;
select is((select r->>'decision' from stale_claim),'claimed','the stale-claim fixture starts claimed');
update atum_private.cloud_occurrences set expires_at=clock_timestamp()-interval '1 second'
  where id=(select (r->>'occurrenceId')::uuid from stale_claim);
create temporary table recovered on commit drop as select pg_temp.claim_v1(gen_random_uuid()) r;
select is((select state||':'||skip_reason from atum_private.cloud_occurrences
  where id=(select (r->>'occurrenceId')::uuid from stale_claim)),'skipped:missed',
  'the next platform claim retires an expired unstarted occurrence');
select ok((select active_occurrence is null and next_due_at>clock_timestamp()
  from atum_private.agent_sweep_state where agent=current_setting('f.agent')::uuid),
  'expired claim recovery clears the fence and coalesces to a future due boundary');
select is((select r->>'reason' from recovered),'not_due',
  'the recovery call returns the authoritative coalesced due time');
update atum_private.agent_sweep_state set next_due_at=clock_timestamp()-interval '1 second'
  where agent=current_setting('f.agent')::uuid;
select is(pg_temp.claim_v1(gen_random_uuid())->>'decision','claimed',
  'a recovered overdue agent can claim again even without a dialogue timestamp');
select pg_temp.clear_claim();

select * from finish();
rollback;
