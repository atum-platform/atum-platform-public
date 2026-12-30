-- Real funded cloud admission uses the canonical insert guard too. This does
-- not add cloud group intake/metadata: C-PAR stays gated by its own rollout.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql
insert into atum_private.matrix_group_room_policies(owner,room,daily_turns)
  values(current_setting('f.owner')::uuid,'!files:test',1);
-- Finish the existing task so a new task is eligible for normal funded admission.
select atum.cloud_controller_operation('16100000-0000-4000-8000-000000000001',repeat('c',64),'invocations',current_setting('f.executor')::uuid,
  jsonb_build_object('operation','complete','executorId',current_setting('f.executor'),'protocol',3,'admission','automatic',
    'leaseToken',(select r->>'leaseToken' from fl),'roomId','!files:test','eventId','$files','requestHash',repeat('a',64),
    'senderDevice','OWNER','invocationId',current_setting('f.invocation'),'outcome','answered','usage',jsonb_build_object('computeSeconds',1)));
create temporary table before_cap as select
  (select count(*) from atum.matrix_invocations) invocations,
  (select count(*) from atum_private.cloud_model_grants) grants,
  (select count(*) from atum.cloud_admission_reservations) reservations;
create function pg_temp.group_cloud_claim() returns jsonb language sql as $$
  select atum.cloud_controller_operation('16100000-0000-4000-8000-000000000001',repeat('c',64),'invocations',current_setting('f.executor')::uuid,
    jsonb_build_object('operation','claim','executorId',current_setting('f.executor'),'protocol',3,'admission','automatic',
      'leaseToken',(select r->>'leaseToken' from fl),'roomId','!files:test','eventId','$next',
      'requestHash',repeat('b',64),'senderDevice','OWNER'));
$$;
select throws_ok('select pg_temp.group_cloud_claim()','PT429','room_cap','funded eligible canonical cloud claim is refused at room cap');
select is((select count(*) from atum.matrix_invocations),(select invocations from before_cap),'cap commits no invocation');
select is((select count(*) from atum_private.cloud_model_grants),(select grants from before_cap),'cap issues no model grant');
select is((select count(*) from atum.cloud_admission_reservations),(select reservations from before_cap),'cap creates no funded reservation');
update atum_private.matrix_group_room_policies set daily_turns=2 where owner=current_setting('f.owner')::uuid and room='!files:test';
create temporary table next_claim as select pg_temp.group_cloud_claim() r;
select is((select r->>'state' from next_claim),'claimed','raising cap resumes the same mature funded claim path');
create function pg_temp.group_cloud_dispatch() returns jsonb language sql as $$
  select atum.cloud_controller_operation('16100000-0000-4000-8000-000000000001',repeat('c',64),'invocations',current_setting('f.executor')::uuid,
    jsonb_build_object('operation','dispatch','executorId',current_setting('f.executor'),'protocol',3,'admission','automatic',
      'leaseToken',(select r->>'leaseToken' from fl),'roomId','!files:test','eventId','$next',
      'requestHash',repeat('b',64),'senderDevice','OWNER','invocationId',(select r->>'invocationId' from next_claim)));
$$;
update atum.matrix_invocations set group_budget_day=(clock_timestamp() at time zone 'UTC')::date-1
  where owner=current_setting('f.owner')::uuid and event='$next';
update atum_private.matrix_group_room_policies set daily_turns=1 where owner=current_setting('f.owner')::uuid and room='!files:test';
select throws_ok('select pg_temp.group_cloud_dispatch()','PT429','room_cap','old-day cloud claim cannot dispatch at today cap');
select is((select count(*) from atum_private.cloud_model_grants),(select grants from before_cap),'midnight refusal issues no model grant');
select is((select count(*) from atum.cloud_admission_reservations),(select reservations from before_cap),'midnight refusal creates no funded reservation');
update atum_private.matrix_group_room_policies set daily_turns=2 where owner=current_setting('f.owner')::uuid and room='!files:test';
select is(pg_temp.group_cloud_dispatch()->>'state','dispatched','admitted cloud turn traverses real funded dispatch');
select is((select count(*) from atum.cloud_admission_reservations),(select reservations+1 from before_cap),'admitted turn retains existing one reservation per invocation');
select ok(not has_function_privilege('authenticated','atum.matrix_group_budget_capabilities(uuid)','EXECUTE'),'group handshake is unavailable to direct DB clients');
select is(atum.matrix_local_executor_capabilities(current_setting('f.owner')::uuid),'{"protocol":2,"hostDevice":true}'::jsonb,'frozen local capabilities stay identical');
select * from finish();
rollback;
