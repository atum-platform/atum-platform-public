begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
-- This file runs in two harnesses. The native upgrade harness commits a populated Main
-- (scripts/sql/weekly-roundup-preflight.sql) BEFORE 0407 is applied, so the migration's own
-- backfill is what seeds it. The CI integration database is migrated empty and only receives
-- identity rows, so there is no Main to find: build the same synthetic Main here, inside this
-- rolled-back transaction, and drive the real backfill function over it.
select exists(select 1 from atum.assistants where is_default and status='active') as populated \gset
\if :populated
\else
\ir ../../scripts/cloud-file-test-fixture.sql
update atum.assistants set is_default=true,created_at=clock_timestamp()-interval '30 days'
 where principal=current_setting('f.agent')::uuid;
insert into atum_private.agent_routine_seed_settings(seed_key,agent,enabled)
 select 'weekly_roundup',null,true where not exists(select 1 from atum_private.agent_routine_seed_settings where seed_key='weekly_roundup' and agent is null);
insert into atum_private.owner_time_zones(owner,zone) values(current_setting('f.owner')::uuid,'Asia/Ho_Chi_Minh') on conflict(owner) do nothing;
-- New Mains get both defaults from the lifecycle triggers; model a pre-0407 account by
-- removing only the roundup, then require the migration's bounded backfill to restore it.
select ok((select count(*)=2 from atum_private.agent_routine_seeds where agent=current_setting('f.agent')::uuid and seed_key in('hoi_tham','weekly_roundup')),'new Main gets both brief and roundup by default');
delete from atum_private.agent_routines where id=(select routine from atum_private.agent_routine_seeds where agent=current_setting('f.agent')::uuid and seed_key='weekly_roundup');
delete from atum_private.agent_routine_seeds where agent=current_setting('f.agent')::uuid and seed_key='weekly_roundup';
select atum_private.weekly_roundup_seed_backfill(200);
\endif
select ok(exists(select 1 from atum_private.agent_routine_seeds where seed_key='weekly_roundup'),'populated upgrade backfilled an existing Main');
select is((select enabled from atum_private.agent_routine_seed_settings where seed_key='weekly_roundup' and agent is null),true,'default ON');
create temp table fixture as select a.owner_principal as owner,a.principal as agent,a.id as assistant,
 r.id as roundup,b.routine as brief from atum.assistants a
 join atum_private.agent_routine_seeds w on w.agent=a.principal and w.seed_key='weekly_roundup'
 join atum_private.agent_routines r on r.id=w.routine
 join atum_private.agent_routine_seeds b on b.agent=a.principal and b.seed_key='hoi_tham' order by a.id limit 1;
-- Both shipped defaults coexist. Exercise real controller and owner reads, and
-- verify each projection retains its own receipt/template rather than picking an agent row.
select is((select count(*) from atum_private.agent_routines r join fixture f on r.agent=f.agent
 where r.id in(f.brief,f.roundup)),2::bigint,'Main has both brief and roundup rows');
select ok((select bool_and((atum_private.agent_job_atum_extension(r)#>>'{creator,templateKey}')=seed.seed_key)
 from fixture f join atum_private.agent_routine_seeds seed on seed.agent=f.agent
 join atum_private.agent_routines r on r.id=seed.routine
 where seed.seed_key in ('hoi_tham','weekly_roundup')),'each seeded job keeps its own template key');
select atum.cloud_controller_agent_routine_inventory(e.controller,e.executor,repeat('c',64),
 '{"profile":"atum.controller-routine-inventory/1","generation":1,"schedules":[]}'::jsonb)
 from fixture f join atum_private.cloud_enrollments e on e.agent=f.agent;
create temp table seeded_feeds as select
 atum.cloud_controller_agent_routines(e.controller,e.executor,repeat('c',64)) as routines,
 atum.cloud_controller_agent_jobs(e.controller,e.executor,repeat('c',64)) as jobs,
 atum.matrix_agent_routines(f.owner,f.assistant) as owner_list
 from fixture f join atum_private.cloud_enrollments e on e.agent=f.agent;
select ok((select count(*)=2 from seeded_feeds,fixture f,
 jsonb_array_elements(seeded_feeds.routines->'routines') item
 where item->>'scheduleId' in (atum_private.agent_routine_schedule_id(f.brief),atum_private.agent_routine_schedule_id(f.roundup))),
 'authenticated routine feed includes both seeded schedules');
select ok((select count(*)=2 from seeded_feeds,fixture f,
 jsonb_array_elements(seeded_feeds.jobs->'jobs') item
 where item->>'jobId' in (atum_private.agent_routine_schedule_id(f.brief),atum_private.agent_routine_schedule_id(f.roundup))),
 'authenticated native-job feed includes both seeded jobs');
select ok((select count(*)=2 from seeded_feeds,fixture f,
 jsonb_array_elements(seeded_feeds.owner_list->'routines') item
 where item->>'id' in (f.brief::text,f.roundup::text)),
 'owner list includes both seeded routines');
select is((select schedule from atum_private.agent_routines where id=(select roundup from fixture)),
 '{"kind":"weekly","weekdays":[1],"hour":8,"minute":0}'::jsonb,'Monday 08:00 weekly schedule');
select ok((select extract(isodow from next_run_at at time zone timezone)=1 and extract(hour from next_run_at at time zone timezone)=8
 from atum_private.agent_routines where id=(select roundup from fixture)),'zone-aware next run');
select is(atum_private.ensure_default_routines((select agent from fixture)),0,'receipt makes seeding idempotent');
select ok(not has_function_privilege('service_role','atum_private.weekly_roundup_coverage(uuid,text,bigint)','EXECUTE'),'coverage is server private');
-- Use a deterministic Monday. Gate deadline uses wall clock: future Monday also represents pending.
create temp table slot as select floor(extract(epoch from atum_private.agent_routine_next_at(
 '{"kind":"weekly","weekdays":[1],"hour":8,"minute":0}','Asia/Ho_Chi_Minh',clock_timestamp()))*1000)::bigint as ms;
select is(atum_private.weekly_roundup_brief_gate(f.agent,atum_private.agent_routine_schedule_id(f.brief),s.ms),'busy','brief waits for pending same-morning roundup') from fixture f,slot s;
select is((atum_private.weekly_roundup_coverage(f.agent,atum_private.agent_routine_schedule_id(f.roundup),s.ms)->>'sinceMs')::bigint,s.ms-604800000,'first coverage seven days') from fixture f,slot s;
select is(atum_private.weekly_roundup_coverage(f.agent,atum_private.agent_routine_schedule_id(f.roundup),s.ms)->>'includesMorningBrief','true','coverage includes today brief') from fixture f,slot s;
-- Existing synthetic executor, lease and funded enrollment from preflight. Terminal evidence
-- is inserted explicitly, so the test exercises the ledger relationships without model spend.
insert into atum_private.cloud_occurrences(owner,agent,executor,schedule_id,occurrence_at_ms,definition_digest,catchup_window_ms,room,state,skip_reason,expires_at)
 select f.owner,f.agent,e.executor,atum_private.agent_routine_schedule_id(f.roundup),s.ms,repeat('e',64),7200000,'!weekly:test','skipped','missed',clock_timestamp()+interval '2 hours'
 from fixture f,slot s,atum_private.cloud_enrollments e where e.agent=f.agent limit 1;
select is(atum_private.weekly_roundup_brief_gate(f.agent,atum_private.agent_routine_schedule_id(f.brief),s.ms),null,'missed roundup lets brief run') from fixture f,slot s;
-- Check completed branch using a real transaction receipt from the seeded invocation.
update atum_private.cloud_occurrences set state='completed',skip_reason=null,outcome='answered',
 transaction_id=gen_random_uuid()
 where room='!weekly:test';
select is(atum_private.weekly_roundup_brief_gate(f.agent,atum_private.agent_routine_schedule_id(f.brief),s.ms),'busy','answered but unpublished still waits') from fixture f,slot s;
update atum_private.cloud_occurrences set published_event='$weekly' where room='!weekly:test';
select is(atum_private.weekly_roundup_brief_gate(f.agent,atum_private.agent_routine_schedule_id(f.brief),s.ms),'superseded','delivered roundup supersedes brief') from fixture f,slot s;
select is((atum_private.weekly_roundup_coverage(f.agent,atum_private.agent_routine_schedule_id(f.roundup),s.ms+604800000)->>'sinceMs')::bigint,s.ms,'next window uses published scheduled instant') from fixture f,slot s;
select is((atum_private.weekly_roundup_coverage(f.agent,atum_private.agent_routine_schedule_id(f.roundup),s.ms+6048000000)->>'sinceMs')::bigint,s.ms+6048000000-2419200000,'long gap capped at 28 days') from fixture f,slot s;
-- Race: the brief was claimed before the roundup published, and is already FIFO head.
insert into atum_private.cloud_occurrences(owner,agent,executor,schedule_id,occurrence_at_ms,definition_digest,catchup_window_ms,room,state,lease_token,expires_at)
 select f.owner,f.agent,e.executor,atum_private.agent_routine_schedule_id(f.brief),s.ms,(select atum_private.agent_routine_digest(r) from atum_private.agent_routines r where r.id=f.brief),7200000,'!dispatch-race:test','claimed',l.token,clock_timestamp()+interval '2 hours'
 from fixture f,slot s,atum_private.cloud_enrollments e,atum_private.matrix_executor_leases l where e.agent=f.agent and l.agent=f.agent limit 1;
insert into atum_private.cloud_agent_queue(owner_principal,agent_principal,source,room_id,occurrence_id,origin_kind,state)
 select owner,agent,'occurrence',room,id,'schedule','queued' from atum_private.cloud_occurrences where room='!dispatch-race:test';
insert into atum_private.cloud_agent_queue(owner_principal,agent_principal,source,room_id,event_id,request_hash,sender_device,origin_kind,state)
 select owner,agent,'matrix','!dispatch-chat:test','$after-roundup',repeat('a',64),'TEST','other','queued' from fixture;
create function pg_temp.agent_take() returns jsonb language sql as $$
 select atum.cloud_controller_agent(e.controller,repeat('c',64),e.executor,
 jsonb_build_object('operation','take','executorId',e.executor,'leaseToken',l.token))
 from fixture f join atum_private.cloud_enrollments e on e.agent=f.agent join atum_private.matrix_executor_leases l on l.agent=f.agent limit 1
$$;
select is(pg_temp.agent_take()#>>'{item,source}','occurrence','brief initially holds FIFO');
create temp table race_dispatch as
 select atum.cloud_controller_occurrence(e.controller,repeat('c',64),e.executor,
 jsonb_build_object('operation','dispatch','executorId',e.executor,'protocol',3,'leaseToken',l.token,'occurrenceId',o.id)) as result
 from fixture f join atum_private.cloud_enrollments e on e.agent=f.agent join atum_private.matrix_executor_leases l on l.agent=f.agent
 join atum_private.cloud_occurrences o on o.agent=f.agent and o.room='!dispatch-race:test' limit 1;
select is((select result->>'skipReason' from race_dispatch),'superseded','dispatch detects published roundup');
select is((select q.state from atum_private.cloud_agent_queue q join atum_private.cloud_occurrences o on o.id=q.occurrence_id where o.room='!dispatch-race:test'),'dropped','same dispatch transaction settles queue');
select ok((select not (result ? 'grants') from race_dispatch),'superseded dispatch has no model grant');
select is(pg_temp.agent_take()#>>'{item,eventId}','$after-roundup','following chat is immediately takeable');
-- Remove only synthetic queue rows so later independent claim fixtures start empty.
delete from atum_private.cloud_agent_queue where room_id in ('!dispatch-race:test','!dispatch-chat:test');
update atum_private.cloud_occurrences set outcome='failed',published_event=null where room='!weekly:test';
select is(atum_private.weekly_roundup_brief_gate(f.agent,atum_private.agent_routine_schedule_id(f.brief),s.ms),null,'failed roundup lets brief run') from fixture f,slot s;
select is((atum_private.weekly_roundup_coverage(f.agent,atum_private.agent_routine_schedule_id(f.roundup),s.ms+604800000)->>'firstRoundup'),'true','failure does not advance watermark') from fixture f,slot s;
-- Exercise real authenticated claim -> same-morning gate -> receipt serialization -> advance.
create temp table live_slot as with now_at as (select date_trunc('minute',clock_timestamp()) as at)
 select n.name as zone,now_at.at
 from now_at,pg_timezone_names n where extract(hour from now_at.at at time zone n.name)=8 limit 1;
update atum_private.agent_routines r set revision=revision+1,timezone=s.zone,
 schedule=case when r.id=f.roundup then jsonb_build_object('kind','weekly','weekdays',jsonb_build_array(extract(isodow from s.at at time zone s.zone)::int),'hour',8,'minute',extract(minute from s.at at time zone s.zone)::int)
 else jsonb_build_object('kind','daily','hour',8,'minute',extract(minute from s.at at time zone s.zone)::int) end,
 next_run_at=s.at from fixture f,live_slot s where r.id in(f.roundup,f.brief);
create function pg_temp.claim_routine(p_routine uuid) returns jsonb language plpgsql as $$
declare r atum_private.agent_routines; e atum_private.cloud_enrollments; l atum_private.matrix_executor_leases;
begin
 select * into r from atum_private.agent_routines where id=p_routine;
 select * into e from atum_private.cloud_enrollments where agent=r.agent limit 1;
 select * into l from atum_private.matrix_executor_leases where agent=r.agent;
 return atum.cloud_controller_occurrence(e.controller,repeat('c',64),e.executor,
 jsonb_build_object('operation','claim','executorId',e.executor,'protocol',3,'leaseToken',l.token,
 'scheduleId',atum_private.agent_routine_schedule_id(r.id),'occurrenceAt',floor(extract(epoch from r.next_run_at)*1000)::bigint,
 'definitionDigest',atum_private.agent_routine_digest(r),'catchupWindowMs',7200000,'roomId','!weekly-claim:test'));
end $$;
select case when extract(isodow from s.at at time zone s.zone)=1
 then throws_ok(format('select pg_temp.claim_routine(%L::uuid)',brief),'P0001','matrix_denied','Monday real claim defers brief')
 else lives_ok(format('select pg_temp.claim_routine(%L::uuid)',brief),'non-Monday real brief claim is unaffected') end from fixture,live_slot s;
create temp table live_claim as select pg_temp.claim_routine(roundup) as result from fixture;
select is((select result->>'state' from live_claim),'claimed','real roundup claims normally');
select ok((select result->'coverage' is not null from live_claim),'claim carries trusted coverage');
select is((select result#>>'{coverage,firstRoundup}' from live_claim),'true','future fixture cannot move current watermark');
update atum_private.cloud_occurrences set state='completed',outcome='answered',transaction_id=gen_random_uuid(),published_event='$live-weekly'
 where id=(select (result->>'occurrenceId')::uuid from live_claim);
create temp table brief_claim as select case when extract(isodow from s.at at time zone s.zone)=1 then pg_temp.claim_routine(brief)
 else (select atum_private.cloud_occurrence_json(o) from atum_private.cloud_occurrences o where o.schedule_id=atum_private.agent_routine_schedule_id(f.brief) and o.room='!weekly-claim:test') end as result from fixture f,live_slot s;
select is((select case when extract(isodow from s.at at time zone s.zone)=1 then result->>'skipReason' else result->>'state' end from brief_claim,live_slot s),
 (select case when extract(isodow from s.at at time zone s.zone)=1 then 'superseded' else 'claimed' end from live_slot s),'real brief disposition follows Monday-only rule');
select ok((select next_run_at>s.at from atum_private.agent_routines r,live_slot s where r.id=(select brief from fixture)),'superseded brief advances exactly once');
select 'ROUNDUP_COVERAGE_WIRE '||(select result->'coverage' from live_claim)::text;

update atum_private.agent_routines set enabled=false where id=(select roundup from fixture);
select is(atum_private.weekly_roundup_brief_gate(f.agent,atum_private.agent_routine_schedule_id(f.brief),s.ms),null,'paused roundup does not suppress brief') from fixture f,slot s;
update atum_private.agent_routines set revision=revision+1,timezone='Asia/Ho_Chi_Minh',enabled=true,schedule='{"kind":"weekly","weekdays":[5],"hour":8,"minute":0}' where id=(select roundup from fixture);
select is(atum_private.weekly_roundup_brief_gate(f.agent,atum_private.agent_routine_schedule_id(f.brief),s.ms),null,'Friday roundup never collides with Monday') from fixture f,slot s;
-- Zone repair must not touch an edited/retimed row.
select atum_private.morning_brief_zone_reconcile((select owner from fixture),'America/New_York');
select is((select timezone from atum_private.agent_routines where id=(select roundup from fixture)),'Asia/Ho_Chi_Minh','retimed row survives zone repair');
delete from atum_private.agent_routines where id=(select roundup from fixture);
select is(atum_private.ensure_default_routines((select agent from fixture)),0,'deleted roundup never recreated');
select ok(not exists(select 1 from atum_private.agent_routines where id=(select roundup from fixture)),'tombstone survives seed attempt');
-- New Main first Monday at least three days after creation; clear only fixture receipt to model new account.
delete from atum_private.agent_routine_seeds where agent=(select agent from fixture) and seed_key='weekly_roundup';
update atum.assistants set created_at=clock_timestamp() where principal=(select agent from fixture);
select atum_private.ensure_default_routines((select agent from fixture));
select ok((select next_run_at>=a.created_at+interval '3 days' from atum_private.agent_routines r join atum.assistants a on a.id=r.assistant
 where r.id=(select routine from atum_private.agent_routine_seeds where agent=(select agent from fixture) and seed_key='weekly_roundup')),'new agent skips Monday under three days');
select atum_private.morning_brief_zone_reconcile((select owner from fixture),'America/New_York');
select is((select r.timezone from atum_private.agent_routine_seeds seed join atum_private.agent_routines r on r.id=seed.routine
 where seed.agent=(select agent from fixture) and seed.seed_key='weekly_roundup'),'America/New_York','untouched roundup follows owner zone correction');
update atum_private.agent_routines set instruction=instruction||'x',revision=revision+1
 where id=(select routine from atum_private.agent_routine_seeds where agent=(select agent from fixture) and seed_key='weekly_roundup');
select atum_private.morning_brief_zone_reconcile((select owner from fixture),'Europe/London');
select ok((select r.instruction like '%x' and r.timezone='America/New_York' from atum_private.agent_routine_seeds seed join atum_private.agent_routines r on r.id=seed.routine
 where seed.agent=(select agent from fixture) and seed.seed_key='weekly_roundup'),'one-byte owner edit survives reconciliation');
delete from atum_private.agent_routines where id=(select routine from atum_private.agent_routine_seeds where agent=(select agent from fixture) and seed_key='weekly_roundup');
delete from atum_private.agent_routine_seeds where agent=(select agent from fixture) and seed_key='weekly_roundup';
insert into atum_private.agent_routine_seed_settings(seed_key,agent,enabled) select 'weekly_roundup',agent,false from fixture;
select is(atum_private.weekly_roundup_enabled((select agent from fixture)),false,'per-agent OFF is an operational kill switch');
select is(atum_private.ensure_default_routines((select agent from fixture)),0,'per-agent OFF overrides default ON');
delete from atum_private.agent_routine_seed_settings where seed_key='weekly_roundup' and agent=(select agent from fixture);
update atum.assistants set is_default=false,display_name='Other assistant' where principal=(select agent from fixture);
select is(atum_private.ensure_default_routines((select agent from fixture)),0,'non-Main agent is never seeded');
select * from finish();
rollback;
