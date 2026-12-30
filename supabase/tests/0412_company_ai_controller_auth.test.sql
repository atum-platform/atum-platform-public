begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\if :{?reuse_seed}
select set_config(key,value,true) from public.company_ai_auth_fixture;
\else
\ir fixtures/0412_company_ai_controller_auth.seed.sql
\endif
-- A current controller enrolled for a DIFFERENT company's executor must not match this run.
select set_config('c412.other',gen_random_uuid()::text,true);
select set_config('c412.other_digest',repeat('4',64),true);
insert into atum_private.cloud_controllers(id) values(current_setting('c412.other')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
values(current_setting('c412.other')::uuid,current_setting('c412.other_digest'));
select set_config('c412.company',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('c412.company')::uuid,'organization');
insert into atum_private.company_workspaces(principal,issuer,display_name,created_by,owner)
values(current_setting('c412.company')::uuid,current_setting('c323.issuer'),'Other company',
  current_setting('c323.owner')::uuid,current_setting('c323.owner')::uuid);
insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at,admission_epoch)
values(current_setting('c412.company')::uuid,current_setting('c323.owner')::uuid,'admin','active',
  current_setting('c323.owner')::uuid,clock_timestamp(),1);
select set_config('c412.work',atum.company_ai_assignment_work(current_setting('c412.other')::uuid,current_setting('c412.other_digest'),null)::text,true);
select atum.company_ai_identity_bound(current_setting('c412.other')::uuid,current_setting('c412.other_digest'),
  current_setting('c412.company')::uuid,(current_setting('c412.work')::jsonb#>>'{_identityWork,0,agentPrincipal}')::uuid,
  (current_setting('c412.work')::jsonb#>>'{_identityWork,0,executorId}')::uuid,
  current_setting('c323.issuer'),'C412OTHER',('@c412-other:'||current_setting('c412.domain')));
update atum_private.cloud_enrollments set state='active',trust='trusted' where controller=current_setting('c412.other')::uuid;
select ok(exists(select 1 from atum_private.cloud_enrollments ce
  join atum_private.company_ai_agents ai on ai.executor=ce.executor
  where ce.controller=current_setting('c412.other')::uuid and ai.company=current_setting('c412.company')::uuid
    and ce.executor<>current_setting('c323.executor')::uuid),'other controller really has another company enrollment');
-- Compare real reservation/hold state, including row counts, across every denied call.
create function pg_temp.funding_state() returns jsonb language sql as $$
  select jsonb_build_object('reservations',(select jsonb_agg(to_jsonb(f) order by id) from atum_private.company_funding_reservations f),
    'holds',(select jsonb_agg(to_jsonb(h) order by id) from ledger.holds h))
$$;
select ok(not has_function_privilege('service_role','atum.company_funding_reserve_v2(uuid,bigint,integer)','EXECUTE'),'legacy company_funding_reserve_v2 is internal only');
select ok(has_function_privilege('service_role','atum.company_funding_reserve_v2(uuid,bigint,integer,uuid,text)','EXECUTE'),'credentialed company_funding_reserve_v2 is exposed');
select set_config('c412.before',pg_temp.funding_state()::text,true);
select throws_ok($q$select atum.company_funding_reserve_v2(current_setting('c323.task1')::uuid,10317213000,120,gen_random_uuid(),repeat('5',64))$q$,'P0001','matrix_denied','company_funding_reserve_v2 refuses unenrolled');
select is(pg_temp.funding_state(),current_setting('c412.before')::jsonb,'denial leaves reservations and holds unchanged');
select set_config('c412.before',pg_temp.funding_state()::text,true);
select throws_ok($q$select atum.company_funding_reserve_v2(current_setting('c323.task1')::uuid,10317213000,120,current_setting('c412.other')::uuid,current_setting('c412.other_digest'))$q$,'P0001','matrix_denied','company_funding_reserve_v2 refuses controller enrolled for another company run');
select is(pg_temp.funding_state(),current_setting('c412.before')::jsonb,'denial leaves reservations and holds unchanged');
select set_config('c412.before',pg_temp.funding_state()::text,true);
select throws_ok($q$select atum.company_funding_reserve_v2(current_setting('c323.task1')::uuid,10317213000,120,current_setting('c323.controller')::uuid,repeat('9',64))$q$,'P0001','matrix_denied','company_funding_reserve_v2 refuses wrong bearer');
select is(pg_temp.funding_state(),current_setting('c412.before')::jsonb,'denial leaves reservations and holds unchanged');
select set_config('c412.before',pg_temp.funding_state()::text,true);
select throws_ok($q$select atum.company_funding_reserve_v2(current_setting('c323.task1')::uuid,10317213000,120,null,null)$q$,'P0001','matrix_denied','company_funding_reserve_v2 refuses null credentials');
select is(pg_temp.funding_state(),current_setting('c412.before')::jsonb,'denial leaves reservations and holds unchanged');
update atum_private.cloud_controllers set retired_at=clock_timestamp() where id=current_setting('c323.controller')::uuid;
select throws_ok($q$select atum.company_funding_reserve_v2(current_setting('c323.task1')::uuid,10317213000,120,current_setting('c323.controller')::uuid,current_setting('c412.digest'))$q$,'P0001','matrix_denied','company_funding_reserve_v2 refuses a retired controller');
update atum_private.cloud_controllers set retired_at=null where id=current_setting('c323.controller')::uuid;
select lives_ok($q$select atum.company_funding_reserve_v2(current_setting('c323.task1')::uuid,10317213000,120,current_setting('c323.controller')::uuid,current_setting('c412.digest'))$q$,'company_funding_reserve_v2 accepts the bound controller');
select ok(not has_function_privilege('service_role','atum.company_funding_check_v2(uuid)','EXECUTE'),'legacy company_funding_check_v2 is internal only');
select ok(has_function_privilege('service_role','atum.company_funding_check_v2(uuid,uuid,text)','EXECUTE'),'credentialed company_funding_check_v2 is exposed');
select set_config('c412.before',pg_temp.funding_state()::text,true);
select throws_ok($q$select atum.company_funding_check_v2((current_setting('c323.reserve1')::jsonb->>'reservationId')::uuid,gen_random_uuid(),repeat('5',64))$q$,'P0001','matrix_denied','company_funding_check_v2 refuses unenrolled');
select is(pg_temp.funding_state(),current_setting('c412.before')::jsonb,'denial leaves reservations and holds unchanged');
select set_config('c412.before',pg_temp.funding_state()::text,true);
select throws_ok($q$select atum.company_funding_check_v2((current_setting('c323.reserve1')::jsonb->>'reservationId')::uuid,current_setting('c412.other')::uuid,current_setting('c412.other_digest'))$q$,'P0001','matrix_denied','company_funding_check_v2 refuses controller enrolled for another company run');
select is(pg_temp.funding_state(),current_setting('c412.before')::jsonb,'denial leaves reservations and holds unchanged');
select set_config('c412.before',pg_temp.funding_state()::text,true);
select throws_ok($q$select atum.company_funding_check_v2((current_setting('c323.reserve1')::jsonb->>'reservationId')::uuid,current_setting('c323.controller')::uuid,repeat('9',64))$q$,'P0001','matrix_denied','company_funding_check_v2 refuses wrong bearer');
select is(pg_temp.funding_state(),current_setting('c412.before')::jsonb,'denial leaves reservations and holds unchanged');
select set_config('c412.before',pg_temp.funding_state()::text,true);
select throws_ok($q$select atum.company_funding_check_v2((current_setting('c323.reserve1')::jsonb->>'reservationId')::uuid,null,null)$q$,'P0001','matrix_denied','company_funding_check_v2 refuses null credentials');
select is(pg_temp.funding_state(),current_setting('c412.before')::jsonb,'denial leaves reservations and holds unchanged');
update atum_private.cloud_controllers set retired_at=clock_timestamp() where id=current_setting('c323.controller')::uuid;
select throws_ok($q$select atum.company_funding_check_v2((current_setting('c323.reserve1')::jsonb->>'reservationId')::uuid,current_setting('c323.controller')::uuid,current_setting('c412.digest'))$q$,'P0001','matrix_denied','company_funding_check_v2 refuses a retired controller');
update atum_private.cloud_controllers set retired_at=null where id=current_setting('c323.controller')::uuid;
select lives_ok($q$select atum.company_funding_check_v2((current_setting('c323.reserve1')::jsonb->>'reservationId')::uuid,current_setting('c323.controller')::uuid,current_setting('c412.digest'))$q$,'company_funding_check_v2 accepts the bound controller');
select ok(not has_function_privilege('service_role','atum.company_funding_settle_v2(uuid,jsonb,integer,text)','EXECUTE'),'legacy company_funding_settle_v2 is internal only');
select ok(has_function_privilege('service_role','atum.company_funding_settle_v2(uuid,jsonb,integer,text,uuid,text)','EXECUTE'),'credentialed company_funding_settle_v2 is exposed');
select set_config('c412.before',pg_temp.funding_state()::text,true);
select throws_ok($q$select atum.company_funding_settle_v2((current_setting('c323.reserve1')::jsonb->>'reservationId')::uuid,'[]'::jsonb,90,(select settlement_key from atum_private.company_funding_reservations where task=current_setting('c323.task1')::uuid),gen_random_uuid(),repeat('5',64))$q$,'P0001','matrix_denied','company_funding_settle_v2 refuses unenrolled');
select is(pg_temp.funding_state(),current_setting('c412.before')::jsonb,'denial leaves reservations and holds unchanged');
select set_config('c412.before',pg_temp.funding_state()::text,true);
select throws_ok($q$select atum.company_funding_settle_v2((current_setting('c323.reserve1')::jsonb->>'reservationId')::uuid,'[]'::jsonb,90,(select settlement_key from atum_private.company_funding_reservations where task=current_setting('c323.task1')::uuid),current_setting('c412.other')::uuid,current_setting('c412.other_digest'))$q$,'P0001','matrix_denied','company_funding_settle_v2 refuses controller enrolled for another company run');
select is(pg_temp.funding_state(),current_setting('c412.before')::jsonb,'denial leaves reservations and holds unchanged');
select set_config('c412.before',pg_temp.funding_state()::text,true);
select throws_ok($q$select atum.company_funding_settle_v2((current_setting('c323.reserve1')::jsonb->>'reservationId')::uuid,'[]'::jsonb,90,(select settlement_key from atum_private.company_funding_reservations where task=current_setting('c323.task1')::uuid),current_setting('c323.controller')::uuid,repeat('9',64))$q$,'P0001','matrix_denied','company_funding_settle_v2 refuses wrong bearer');
select is(pg_temp.funding_state(),current_setting('c412.before')::jsonb,'denial leaves reservations and holds unchanged');
select set_config('c412.before',pg_temp.funding_state()::text,true);
select throws_ok($q$select atum.company_funding_settle_v2((current_setting('c323.reserve1')::jsonb->>'reservationId')::uuid,'[]'::jsonb,90,(select settlement_key from atum_private.company_funding_reservations where task=current_setting('c323.task1')::uuid),null,null)$q$,'P0001','matrix_denied','company_funding_settle_v2 refuses null credentials');
select is(pg_temp.funding_state(),current_setting('c412.before')::jsonb,'denial leaves reservations and holds unchanged');
update atum_private.cloud_controllers set retired_at=clock_timestamp() where id=current_setting('c323.controller')::uuid;
select throws_ok($q$select atum.company_funding_settle_v2((current_setting('c323.reserve1')::jsonb->>'reservationId')::uuid,'[]'::jsonb,90,(select settlement_key from atum_private.company_funding_reservations where task=current_setting('c323.task1')::uuid),current_setting('c323.controller')::uuid,current_setting('c412.digest'))$q$,'P0001','matrix_denied','company_funding_settle_v2 refuses a retired controller');
update atum_private.cloud_controllers set retired_at=null where id=current_setting('c323.controller')::uuid;
select lives_ok($q$select atum.company_funding_settle_v2((current_setting('c323.reserve1')::jsonb->>'reservationId')::uuid,'[]'::jsonb,90,(select settlement_key from atum_private.company_funding_reservations where task=current_setting('c323.task1')::uuid),current_setting('c323.controller')::uuid,current_setting('c412.digest'))$q$,'company_funding_settle_v2 accepts the bound controller');
select ok(not has_function_privilege('service_role','atum.company_ai_publish_check(uuid,uuid,text,bigint)','EXECUTE'),'legacy company_ai_publish_check is internal only');
select ok(has_function_privilege('service_role','atum.company_ai_publish_check(uuid,uuid,text,bigint,uuid,text)','EXECUTE'),'credentialed company_ai_publish_check is exposed');
select set_config('c412.before',pg_temp.funding_state()::text,true);
select throws_ok($q$select atum.company_ai_publish_check(current_setting('c323.task1')::uuid,current_setting('c323.outbox1')::uuid,current_setting('c323.scope1'),0,gen_random_uuid(),repeat('5',64))$q$,'P0001','matrix_denied','company_ai_publish_check refuses unenrolled');
select is(pg_temp.funding_state(),current_setting('c412.before')::jsonb,'denial leaves reservations and holds unchanged');
select set_config('c412.before',pg_temp.funding_state()::text,true);
select throws_ok($q$select atum.company_ai_publish_check(current_setting('c323.task1')::uuid,current_setting('c323.outbox1')::uuid,current_setting('c323.scope1'),0,current_setting('c412.other')::uuid,current_setting('c412.other_digest'))$q$,'P0001','matrix_denied','company_ai_publish_check refuses controller enrolled for another company run');
select is(pg_temp.funding_state(),current_setting('c412.before')::jsonb,'denial leaves reservations and holds unchanged');
select set_config('c412.before',pg_temp.funding_state()::text,true);
select throws_ok($q$select atum.company_ai_publish_check(current_setting('c323.task1')::uuid,current_setting('c323.outbox1')::uuid,current_setting('c323.scope1'),0,current_setting('c323.controller')::uuid,repeat('9',64))$q$,'P0001','matrix_denied','company_ai_publish_check refuses wrong bearer');
select is(pg_temp.funding_state(),current_setting('c412.before')::jsonb,'denial leaves reservations and holds unchanged');
select set_config('c412.before',pg_temp.funding_state()::text,true);
select throws_ok($q$select atum.company_ai_publish_check(current_setting('c323.task1')::uuid,current_setting('c323.outbox1')::uuid,current_setting('c323.scope1'),0,null,null)$q$,'P0001','matrix_denied','company_ai_publish_check refuses null credentials');
select is(pg_temp.funding_state(),current_setting('c412.before')::jsonb,'denial leaves reservations and holds unchanged');
update atum_private.cloud_controllers set retired_at=clock_timestamp() where id=current_setting('c323.controller')::uuid;
select throws_ok($q$select atum.company_ai_publish_check(current_setting('c323.task1')::uuid,current_setting('c323.outbox1')::uuid,current_setting('c323.scope1'),0,current_setting('c323.controller')::uuid,current_setting('c412.digest'))$q$,'P0001','matrix_denied','company_ai_publish_check refuses a retired controller');
update atum_private.cloud_controllers set retired_at=null where id=current_setting('c323.controller')::uuid;
select lives_ok($q$select atum.company_ai_publish_check(current_setting('c323.task1')::uuid,current_setting('c323.outbox1')::uuid,current_setting('c323.scope1'),0,current_setting('c323.controller')::uuid,current_setting('c412.digest'))$q$,'company_ai_publish_check accepts the bound controller');
select is(atum.company_ai_publish_check(current_setting('c323.task1')::uuid,current_setting('c323.outbox1')::uuid,current_setting('c323.scope1'),0,current_setting('c323.controller')::uuid,current_setting('c412.digest'))->>'verdict','publish','bound controller receives the exact publication destination');
update atum_private.cloud_enrollments set state='revoked' where executor=current_setting('c323.executor')::uuid;
select throws_ok($q$select atum.company_funding_reserve_v2(current_setting('c323.task1')::uuid,10317213000,120,current_setting('c323.controller')::uuid,current_setting('c412.digest'))$q$,'P0001','matrix_denied','reserve refuses revoked enrollment');
select lives_ok($q$select atum.company_funding_settle_v2((current_setting('c323.reserve1')::jsonb->>'reservationId')::uuid,'[]'::jsonb,90,(select settlement_key from atum_private.company_funding_reservations where task=current_setting('c323.task1')::uuid),current_setting('c323.controller')::uuid,current_setting('c412.digest'))$q$,'settlement still works after enrollment revocation');
update atum_private.cloud_enrollments set state='active',trust='pending' where executor=current_setting('c323.executor')::uuid;
select throws_ok($q$select atum.company_funding_reserve_v2(current_setting('c323.task1')::uuid,10317213000,120,current_setting('c323.controller')::uuid,current_setting('c412.digest'))$q$,'P0001','matrix_denied','reserve refuses untrusted enrollment');
select is(atum.company_funding_check_v2(gen_random_uuid(),current_setting('c323.controller')::uuid,current_setting('c412.digest'))#>>'{error,code}','budget_exhausted','current controller retains unknown reservation contract');
select throws_ok($q$select atum.company_funding_check_v2(gen_random_uuid(),null,null)$q$,'P0001','matrix_denied','unknown reservation still requires current credentials');
select * from finish();
rollback;
