-- 0387 review: the F9 recovery and its receipt trigger sit on the live cloud path
-- (atum.cloud_admission_expire is the every-minute pg_cron tick; the trigger is on
-- atum_private.cloud_occurrences). Cloud occurrences must keep their predecessor
-- behaviour, and the legacy admission expiry must never depend on the Mac recovery.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql

create function pg_temp.term() returns uuid language sql as $$
  select token from atum_private.matrix_executor_leases where agent=current_setting('f.agent')::uuid $$;
create function pg_temp.occ(p_input jsonb) returns jsonb language sql as $$
  select atum.cloud_controller_occurrence('16100000-0000-4000-8000-000000000001',repeat('c',64),
    current_setting('f.executor')::uuid,jsonb_build_object('executorId',current_setting('f.executor'))||p_input) $$;
create function pg_temp.claim(p_schedule text) returns uuid language sql as $$
  select (pg_temp.occ(jsonb_build_object('operation','claim','protocol',3,'leaseToken',pg_temp.term()::text,
    'scheduleId',p_schedule,'occurrenceAt',floor(extract(epoch from clock_timestamp())*1000)::bigint-1000,
    'definitionDigest',repeat('9',64),'catchupWindowMs',1800000,'roomId','!cron:test'))->>'occurrenceId')::uuid $$;
create function pg_temp.dispatch(p_occurrence uuid) returns jsonb language sql as $$
  select pg_temp.occ(jsonb_build_object('operation','dispatch','protocol',3,'leaseToken',pg_temp.term()::text,
    'occurrenceId',p_occurrence)) $$;
create function pg_temp.row(p_occurrence uuid) returns text language sql as $$
  select o.state||':'||o.outcome||':'||coalesce(o.outcome_code,'none')||':'||coalesce(o.outcome_disposition,'none')
    ||':'||(select i.outcome from atum_private.cloud_invocation_outcomes i where i.invocation=o.id)
  from atum_private.cloud_occurrences o where o.id=p_occurrence $$;

-- Finish the fixture's foreground turn so its reservation does not hold the agent busy, and give
-- the agent its D1 home (every production cloud agent has one; 0384 binds its occurrences).
select atum.cloud_controller_invocation('16100000-0000-4000-8000-000000000001',jsonb_build_object(
  'operation','complete','executorId',current_setting('f.executor'),'protocol',3,'admission','automatic',
  'leaseToken',pg_temp.term(),'roomId','!files:test','eventId','$files',
  'requestHash',repeat('a',64),'senderDevice','OWNER','invocationId',current_setting('f.invocation'),
  'outcome','answered','usage',jsonb_build_object('computeSeconds',1)));
select atum.matrix_agent_home_read(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid);

-- ── A cloud row with the same typed receipt keeps its recorded outcome after publication ─────────
select set_config('f.receipt',pg_temp.claim('f9-cloud-receipt')::text,true);
select is(pg_temp.dispatch(current_setting('f.receipt')::uuid)->>'state','dispatched','the cloud occurrence dispatches');
select is(pg_temp.occ(jsonb_build_object('operation','complete','protocol',4,'occurrenceId',current_setting('f.receipt'),
  'outcome','uncertain','usage',jsonb_build_object('computeSeconds',1),
  'occurrenceOutcome','{"profile":"atum.occurrence-outcome/1","stage":"delivery","code":"delivery_failed","retryable":false,"disposition":"uncertain","native":null}'::jsonb))
  ->>'outcome','uncertain','the controller settles it uncertain with a typed delivery_failed receipt (protocol 4)');
select ok((select placement_authority is not null from atum_private.cloud_occurrences
  where id=current_setting('f.receipt')::uuid),'the cloud row is bound like every post-0384 row');
select is(pg_temp.occ(jsonb_build_object('operation','published','protocol',3,'occurrenceId',current_setting('f.receipt'),
  'publishedEvent','$f9-cloud'))->>'publishedEvent','$f9-cloud','its later publication receipt is recorded');
select is(pg_temp.row(current_setting('f.receipt')::uuid),'completed:uncertain:delivery_failed:uncertain:uncertain',
  'a cloud occurrence''s settled outcome and receipt are never rewritten by the Mac reconciliation trigger');

-- ── A prod-shaped expired, answered, unpublished cloud occurrence is not recovered ──────────────
select set_config('f.unpublished',pg_temp.claim('f9-cloud-unpublished')::text,true);
select pg_temp.dispatch(current_setting('f.unpublished')::uuid);
select is(pg_temp.occ(jsonb_build_object('operation','complete','protocol',3,'occurrenceId',current_setting('f.unpublished'),
  'outcome','answered','usage',jsonb_build_object('computeSeconds',1)))->>'outcome','answered','a cloud occurrence completes answered');
update atum_private.cloud_occurrences set expires_at=clock_timestamp()-interval '2 days'
  where id=current_setting('f.unpublished')::uuid;
update atum_private.cloud_invocation_outcomes set settled_at=clock_timestamp()-interval '2 days'
  where invocation=current_setting('f.unpublished')::uuid;
select atum.cloud_admission_expire(100);
select is(pg_temp.row(current_setting('f.unpublished')::uuid),'completed:answered:none:none:answered',
  'an expired unpublished cloud answer keeps its predecessor outcome (recovery is Mac-only)');

-- ── The live admission expiry never depends on the Mac recovery ─────────────────────────────────
select set_config('f.open',pg_temp.claim('f9-cloud-open')::text,true);
select set_config('f.reservation',pg_temp.dispatch(current_setting('f.open')::uuid)#>>'{budget,reservationId}',true);
select is((select state from atum.cloud_admission_reservations where id=current_setting('f.reservation')::uuid),'open',
  'a dispatched cloud occurrence holds an open admission');
update atum.cloud_admission_reservations set expires_at=clock_timestamp()-interval '1 second'
  where id=current_setting('f.reservation')::uuid;
create or replace function atum_private.mac_job_publication_expire(p_limit integer default 100)
returns integer language plpgsql as $fn$ begin raise exception 'simulated F9 recovery failure'; end $fn$;
select is(atum.cloud_admission_expire(100),1,'the expiry tick still expires the admission when the Mac recovery fails');
select isnt((select state from atum.cloud_admission_reservations where id=current_setting('f.reservation')::uuid),'open',
  'and the expired admission is closed, releasing the owner''s funds');

select * from finish();
rollback;
