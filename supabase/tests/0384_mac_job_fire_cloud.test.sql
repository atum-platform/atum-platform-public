-- 0384 review: the shared occurrence/arm/grant authority must keep the cloud contract unchanged for an
-- agent that has a D1 home (every production agent). The shared fixture's agent gets its home here,
-- so placement fencing is live: a restart's requeue still dispatches, a fenced cloud term is told
-- `stale_term` (its terminal 'lost'), a fenced grant is `revoked`, and a revoked enrollment's claimed
-- occurrence is still durably skipped.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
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
  select token from atum_private.matrix_executor_leases where agent=current_setting('f.agent')::uuid $$;
create function pg_temp.gen() returns bigint language sql as $$
  select generation from atum_private.cloud_lease_generations where agent=current_setting('f.agent')::uuid $$;
-- A restart: the old term ends, a new one (a new lease token and generation) begins (as 0239's suite).
create function pg_temp.rotate() returns uuid language plpgsql as $$
begin
  perform atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',jsonb_build_object('operation','release',
    'executorId',current_setting('f.executor'),'protocol',3,'leaseToken',pg_temp.term()));
  perform atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',jsonb_build_object('operation','acquire',
    'executorId',current_setting('f.executor'),'protocol',3,'readiness',jsonb_build_object('runtimeRevision','64d4840438',
    'capabilities','["browser","files","models","shell"]'::jsonb,'definitionRevision',7)));
  return pg_temp.term();
end $$;
create function pg_temp.agent(p_input jsonb) returns jsonb language sql as $$
  select atum.cloud_controller_agent('16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
    jsonb_build_object('executorId',current_setting('f.executor'))||p_input) $$;
create function pg_temp.take() returns jsonb language sql as $$
  select pg_temp.agent(jsonb_build_object('operation','take','leaseToken',pg_temp.term())) $$;
create function pg_temp.occ(p_op text,p_extra jsonb default '{}') returns jsonb language sql as $$
  select atum.cloud_controller_occurrence('16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
    jsonb_build_object('operation',p_op,'executorId',current_setting('f.executor'),'protocol',3)||
    case when p_op in ('claim','dispatch') then jsonb_build_object('leaseToken',pg_temp.term()::text) else '{}'::jsonb end||p_extra) $$;
create function pg_temp.claim(p_schedule text) returns jsonb language sql as $$
  select pg_temp.occ('claim',jsonb_build_object('scheduleId',p_schedule,'occurrenceAt',floor(extract(epoch from clock_timestamp())*1000)::bigint-1000,
    'definitionDigest',repeat('9',64),'catchupWindowMs',1800000,'roomId','!cron:test')) $$;
create function pg_temp.occurrence(p_id text) returns atum_private.cloud_occurrences language sql as $$
  select o from atum_private.cloud_occurrences o where o.id=p_id::uuid $$;
create function pg_temp.token_state(p_token text) returns text language sql as $$
  select atum.cloud_model_grant_check(encode(extensions.digest(p_token,'sha256'),'hex'),'16100000-0000-4000-8000-000000000001',repeat('c',64))->>'state' $$;
create function pg_temp.epoch(p_delta integer) returns void language sql as $$
  update atum_private.agent_home_placements set home_epoch=home_epoch+p_delta where agent_principal=current_setting('f.agent')::uuid $$;

-- Finish the fixture's foreground turn so its reservation does not hold the agent busy.
select atum.cloud_controller_invocation('16100000-0000-4000-8000-000000000001',jsonb_build_object(
  'operation','complete','executorId',current_setting('f.executor'),'protocol',3,'admission','automatic',
  'leaseToken',pg_temp.term(),'roomId','!files:test','eventId','$files',
  'requestHash',repeat('a',64),'senderDevice','OWNER','invocationId',current_setting('f.invocation'),
  'outcome','answered','usage',jsonb_build_object('computeSeconds',1)));
select atum.matrix_agent_home_read(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid);
select ok((select home_id is not null and location_kind='cloud' and state='active' from atum_private.agent_home_placements
  where agent_principal=current_setting('f.agent')::uuid),'the cloud agent has a current D1 home (placement fencing is live)');

-- ── Rows in flight when 0384 applies carry no binding; they finish as before ─────────────────────
create temporary table c5 on commit drop as select pg_temp.claim('d1-legacy') r;
update atum_private.cloud_occurrences set placement_authority=null where id=(select (r->>'occurrenceId')::uuid from c5);
select is(pg_temp.occ('dispatch',jsonb_build_object('occurrenceId',(select r->>'occurrenceId' from c5)))->>'state','dispatched',
  'an occurrence claimed before 0384 (no binding) still dispatches on the term that holds it, not stranded claimed');
select is(pg_temp.occ('complete',jsonb_build_object('occurrenceId',(select r->>'occurrenceId' from c5),
  'outcome','answered','usage',jsonb_build_object('computeSeconds',1)))->>'outcome','answered','and settles once');

-- ── A restart's requeue (0239) under a D1 home ──────────────────────────────────────────────────
create temporary table c1 on commit drop as select pg_temp.claim('d1-requeue') r;
create temporary table s1 on commit drop as select pg_temp.agent(jsonb_build_object('operation','enqueue','source','occurrence',
  'occurrenceId',(select r->>'occurrenceId' from c1),'origin','{"kind":"schedule"}'::jsonb)) r;
select pg_temp.take();
select is(pg_temp.occ('dispatch',jsonb_build_object('occurrenceId',(select r->>'occurrenceId' from c1)))->>'state','dispatched',
  'the first term dispatches its occurrence');
select pg_temp.agent(jsonb_build_object('operation','dispatched','seq',(select (r->>'seq')::bigint from s1),
  'leaseToken',pg_temp.term(),'invocationId',(select r->>'occurrenceId' from c1)));
select is(((pg_temp.occurrence((select r->>'occurrenceId' from c1))).placement_authority->>'executorTerm')::bigint,pg_temp.gen(),
  'the occurrence is bound to the term that claimed it');
select pg_temp.rotate();
select pg_temp.agent(jsonb_build_object('operation','requeue','seq',(select (r->>'seq')::bigint from s1),'leaseToken',pg_temp.term(),
  'leaseGeneration',pg_temp.gen(),'occurrenceId',(select r->>'occurrenceId' from c1),'effect','read_only','tools','["read_file"]'::jsonb));
select is((select (o).state||':'||((o).placement_authority->>'executorTerm')||':'||((o).placement_authority->>'leaseId')
  from (select pg_temp.occurrence((select r->>'occurrenceId' from c1)) o) s),
  'claimed:'||pg_temp.gen()||':'||pg_temp.term(),'the requeue rebinds the put-back occurrence to the taking term');
select pg_temp.take();
create temporary table d2 on commit drop as
  select pg_temp.occ('dispatch',jsonb_build_object('occurrenceId',(select r->>'occurrenceId' from c1))) r;
select is((select r->>'state' from d2),'dispatched','the restarted term dispatches the put-back occurrence (not stranded)');
select is(pg_temp.token_state((select r#>>'{grants,model,token}' from d2)),'active','its model grant is live on the current placement');

-- ── A move fences the cloud term with its own vocabulary ──────────────────────────────────────
select pg_temp.epoch(1);
select is(pg_temp.token_state((select r#>>'{grants,model,token}' from d2)),'revoked',
  'a moved placement makes the grant revoked (the predecessor answer), never an exception');
select is(pg_temp.err(format('select pg_temp.occ(%L,%L)','complete',jsonb_build_object('occurrenceId',(select r->>'occurrenceId' from d2),
  'outcome','answered','usage',jsonb_build_object('computeSeconds',1)))),'P0001:matrix_denied:wrong_state',
  'the put-back run is still completed only through the agent home commit (0239)');
select pg_temp.epoch(-1);
create temporary table c3 on commit drop as select pg_temp.claim('d1-move') r;
select pg_temp.epoch(1);
select is(pg_temp.err(format('select pg_temp.occ(%L,%L)','dispatch',jsonb_build_object('occurrenceId',(select r->>'occurrenceId' from c3)))),
  'P0001:matrix_denied:stale_term','a move between claim and dispatch is the cloud contract''s stale_term');
select is((select count(*) from atum_private.cloud_model_grants where invocation=(select (r->>'occurrenceId')::uuid from c3)),0::bigint,
  'the fenced dispatch minted no grant');
select pg_temp.epoch(-1);

-- ── A revoked enrollment still records its claimed occurrence (0181/0230) ───────────────────────
create temporary table c4 on commit drop as select pg_temp.claim('d1-revoke') r;
select atum.cloud_enrollment_revoke(current_setting('f.owner')::uuid,
  (select id from atum_private.cloud_enrollments where executor=current_setting('f.executor')::uuid));
select is(atum.cloud_controller_occurrence('16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
  jsonb_build_object('operation','dispatch','executorId',current_setting('f.executor'),'protocol',3,
    'leaseToken',(select r->>'leaseToken' from fl),'occurrenceId',(select r->>'occurrenceId' from c4)))->>'skipReason',
  'revoked','a revoked enrollment durably skips its claimed occurrence under a D1 home');
select * from finish();
rollback;
