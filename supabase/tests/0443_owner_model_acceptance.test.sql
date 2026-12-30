-- Harness-only suite: it needs the history fixtures that scripts/test-cloud-native.sh
-- creates (ATUM_CLOUD_TEST_ONLY=0443_owner_model_*). The plain CI pgTAP loop has none.
select to_regclass('public.o0_history_shape') is null as o0_harness_absent \gset
\if :o0_harness_absent
select plan(1);
select pass('owner-model O0 suite runs under scripts/test-cloud-native.sh (needs its history fixtures)');
select * from finish();
\quit
\endif
begin isolation level repeatable read;
select no_plan();
select is(to_regclass('atum_private.company_private_cos_erasure_intents') is not null,
 (select name='0443_owner_model_read_model' from public.o0_history_shape),'0404 capability matches selected shape');
select is(to_regclass('atum_private.company_agent_audiences') is not null,
 (select name in ('0443_owner_model_read_model','0443_owner_model_native_no_apple') from public.o0_history_shape),'0442 capability matches selected shape');
select is(to_regclass('atum_private.apple_transactions') is not null,
 (select name in ('0443_owner_model_read_model','0443_owner_model_apple') from public.o0_history_shape),'Apple capability matches selected shape');
select is(to_regclass('atum_private.owner_languages') is not null,
 (select name in ('0443_owner_model_read_model','0443_owner_model_native_no_apple') from public.o0_history_shape),'0441 capability matches selected shape');
select case when (select name='0443_owner_model_held' from public.o0_history_shape) then
 results_eq($q$select version from public.o0_replayed_migrations where version between '0420' and '0442' order by version$q$,
 $q$values ('0420'),('0421'),('0422'),('0423'),('0424'),('0425'),('0426'),('0427'),('0431'),('0433'),('0434'),('0435'),('0436'),('0437'),('0438')$q$,
 'production sequential 0420–0442 history exactly matches coordinator inventory')
 else pass('nonproduction capability combination explicitly selected') end;

select results_eq('select * from atum.owner_model_check() order by 1,3,4',
 'select * from public.o0_expected_info order by 1,3,4','consolidated lifecycle graph: exact information rows and zero errors');
select is((select count(distinct state) from atum_private.company_private_cos_pairs),5::bigint,'all five pair lifecycle states coexist');
select is((select count(distinct state) from atum_private.company_private_cos_identity_jobs),5::bigint,'desired/provisioned/bound/attention/retired jobs coexist');
select ok(exists(select 1 from atum_private.agent_hire_seats s where atum_private.agent_seat_paused(s)),'paused personal seat retained');
select ok(exists(select 1 from atum_private.agent_hire_seats s join atum.assistants a on a.id=s.assistant_id where a.status='active' and not atum_private.agent_seat_paused(s)),'active personal seat retained');
select ok(exists(select 1 from atum_private.cloud_model_grants),'company run has real model grant');
select ok(exists(select 1 from atum_private.company_ai_runs),'company run lineage is populated');
select ok(exists(select 1 from ledger.company_starter_claims),'company starter claim retained');
select ok(exists(select 1 from ledger.company_operator_grants),'operator grant retained');
select ok(exists(select 1 from ledger.company_member_transfers),'member transfer retained');
select ok(exists(select 1 from atum.matrix_agents where app_id is not null),'app proxy retained outside agent registry');
select ok(exists(select 1 from atum_private.pet_companions),'pet retained');
select ok(exists(select 1 from atum.cloud_admission_reservations where subscription_fallback_reason is not null and state='settled'),'settled fallback reservation retained');
select ok(exists(select 1 from atum_private.company_funding_reservations r join ledger.holds h on h.id=r.hold where h.state='open')
 and exists(select 1 from atum_private.company_funding_reservations r join ledger.holds h on h.id=r.hold where h.state<>'open'),'open and settled company funding coexist');
-- P7: each actor has a distinct real principal, claims and company role. O0 is
-- operator-only: all five entry shapes must fail before private serialization.
-- No service credential is attributed to an end user. Gateway confused-deputy
-- tests belong to the gateway and are listed in the handoff.
create temp table o0_actors as
select name,id from public.o0_people where name in ('admin','member')
union all select 'owner',created_by from atum_private.company_workspaces where principal=(select (row->>'company')::uuid from public.fp_legacy_before limit 1)
union all select 'cos',agent from atum_private.company_ai_agents where enabled limit 4;
select is((select count(*) from o0_actors),4::bigint,'four distinct P7 actors');
create temp table o0_attempts(actor text,principal uuid,operation text,object_name text,statement text);
insert into o0_attempts
select a.name,a.id,op,rel,case op
 when 'read' then format('select * from %s limit 1',rel)
 when 'list' then format('select * from %s',rel)
 when 'export' then format('select jsonb_agg(to_jsonb(v)) from %s v',rel)
 when 'target' then format('select * from %s where false for update',rel)
 when 'instruct' then format('delete from %s where false',rel) end
from o0_actors a cross join unnest(array['read','list','export','target','instruct']) op
cross join unnest(array['atum_private.owner_model_owners','atum_private.owner_model_registry',
 'atum_private.owner_model_agents','atum_private.owner_model_check_runs','atum_private.owner_model_check_results']) rel;
insert into o0_attempts
select a.name,a.id,op,fn,case fn when 'atum_private.owner_model_audience_homes' then
 format('select %s(%L::uuid)',fn,(select agent from atum_private.company_private_cos_identity_jobs where state='bound' limit 1))
 else format('select %s()',fn) end
from o0_actors a cross join unnest(array['read','list','export','target','instruct']) op
cross join unnest(array['atum.owner_model_check','atum_private.owner_model_check_record','atum.owner_model_health','atum_private.owner_model_audience_homes']) fn;
-- Run each entry separately under authenticated with the actor claims. Functions
-- have no target/instruct overloads: these are attempts to use their EXECUTE
-- entry point for that purpose, refused by ACL before interpretation.
create function pg_temp.p7_attempt(actor uuid,stmt text) returns text language plpgsql as $$
begin
 perform set_config('request.jwt.claims',jsonb_build_object('sub',actor,'role','authenticated')::text,true);
 execute 'set local role authenticated';
 begin
   execute stmt;
 exception when others then
   execute 'reset role';
   return sqlstate;
 end;
 execute 'reset role';return 'allowed';
end $$;
select is(pg_temp.p7_attempt(principal,statement),'42501',
 'P7 '||actor||' / '||operation||' / '||object_name) from o0_attempts order by actor,operation,object_name;
select is((select count(*) from o0_attempts),180::bigint,'complete 4 actors x 5 operations x 9 new objects');
-- Rule injections operate on real data in isolated savepoints. Constraint guards
-- are bypassed only to represent corruption that a diagnostic must detect.
savepoint inject;
set local session_replication_role=replica;
update atum.matrix_agents set owner=(select agent from atum_private.company_private_cos_identity_jobs where state='bound' limit 1)
 where principal=(select principal from atum.assistants where is_default and owner_principal=(select id from public.o0_people where name='owner'));
select ok(exists(select 1 from atum.owner_model_check() where rule_code='V1'),'V1 invalid owner kind');
update atum_private.agent_home_placements set owner_principal=(select id from public.o0_people where name='owner');
select ok(exists(select 1 from atum.owner_model_check() where rule_code='V5'),'V5 home/enrollment binding mismatch');
rollback to inject;
savepoint inject;
update atum.assistants set is_default=false where is_default and owner_principal=(select id from public.o0_people where name='owner');
select ok(exists(select 1 from atum.owner_model_check() where rule_code='V4'),'V4 active personal agents without a main');
rollback to inject;
savepoint inject;
update atum_private.company_private_cos_pairs set membership_epoch=membership_epoch+1 where state='ready';
select ok(exists(select 1 from atum.owner_model_check() where rule_code='V3'),'V3 stale membership incarnation');
rollback to inject;
savepoint inject;
delete from atum_private.company_private_cos_purge_receipts;
select ok(exists(select 1 from atum.owner_model_check() where rule_code='V3'),'V3 purged pair needs receipt');
rollback to inject;
savepoint inject;
update atum_private.agent_hire_seats set owner=(select principal from atum_private.company_workspaces limit 1);
select ok(exists(select 1 from atum.owner_model_check() where rule_code='V7'),'V7 personal seat belongs to person owning the assistant');
rollback to inject;
savepoint inject;
insert into ledger.allowance_claims(principal,kind,amount) select principal,'standard',1 from atum_private.company_workspaces limit 1;
select ok(exists(select 1 from atum.owner_model_check() where rule_code='V8'),'V8 allowance cannot belong to company');
rollback to inject;
savepoint inject;
set local session_replication_role=replica;
update atum.assistants set principal=(select agent from atum_private.company_ai_agents where enabled limit 1)
 where id=(select id from atum.assistants where not is_default and status='active' limit 1);
select ok(exists(select 1 from atum.owner_model_check() where rule_code='V2'),'V2 duplicate runnable registry sources');
rollback to inject;
savepoint inject;
update atum.cloud_admission_reservations set agent=(select agent from atum_private.company_ai_agents where enabled limit 1);
select ok(exists(select 1 from atum.owner_model_check() where rule_code='V6'),'V6 reservation owner and agent lineage');
rollback to inject;
-- Ordinary FK-valid grant mutations must still fail the complete lineage check.
savepoint inject;
with changed as (update atum_private.cloud_model_grants g set executor=(select x.id from atum.matrix_executors x where x.owner=g.owner and x.agent<>g.agent limit 1) returning *)
select is((select count(*) from changed),1::bigint,'V6 probe changes one grant: same-owner executor of another agent');
set constraints all immediate;
select ok(exists(select 1 from atum.owner_model_check() where rule_code='V6'),'V6 detects same-owner executor of another agent');
rollback to inject;
savepoint inject;
with changed as (update atum_private.cloud_model_grants g set company_task=(select r.task from atum_private.company_ai_runs r where r.task<>g.company_task limit 1) returning *)
select is((select count(*) from changed),1::bigint,'V6 probe changes one grant: another existing company task');
set constraints all immediate;
select ok(exists(select 1 from atum.owner_model_check() where rule_code='V6'),'V6 detects another existing company task');
rollback to inject;
savepoint inject;
with changed as (update atum_private.cloud_model_grants g set company_funding_reservation=(select f.id from atum_private.company_funding_reservations f where f.id<>g.company_funding_reservation limit 1) returning *)
select is((select count(*) from changed),1::bigint,'V6 probe changes one grant: another existing funding reservation');
set constraints all immediate;
select ok(exists(select 1 from atum.owner_model_check() where rule_code='V6'),'V6 detects another existing funding reservation');
rollback to inject;
savepoint inject;
with changed as (update atum_private.cloud_model_grants g set enrollment=(select n.id from atum_private.cloud_enrollments n where n.id<>g.enrollment limit 1) returning *)
select is((select count(*) from changed),1::bigint,'V6 probe changes one grant: another existing enrollment');
set constraints all immediate;
select ok(exists(select 1 from atum.owner_model_check() where rule_code='V6'),'V6 detects another existing enrollment');
rollback to inject;
savepoint inject;
update atum.cloud_admission_reservations set expires_at=now()-interval '2 hours' where state='open';
select ok(exists(select 1 from atum.owner_model_check() where rule_code='V12'),'V12 overdue open hold');
rollback to inject;
savepoint inject;
set local session_replication_role=replica;
insert into atum_private.agent_sweep_state(agent,owner,assistant,next_due_at)
select c.agent,c.company,a.id,now() from atum_private.company_ai_agents c cross join atum.assistants a
 where c.enabled and a.status='retired' limit 1;
select ok(exists(select 1 from atum.owner_model_check() where rule_code='V9'),'V9 company-owned agent in personal automation');
rollback to inject;
savepoint inject;
set local session_replication_role=replica;
delete from atum_private.aliases where principal=(select id from public.o0_people where name='owner');
select ok(exists(select 1 from atum.owner_model_check() where rule_code='V14'),'V14 live principal lacks canonical handle');
rollback to inject;
select results_eq('select * from atum.owner_model_check() order by 1,3,4',
 'select * from public.o0_expected_info order by 1,3,4','injections leave exact original graph');
select * from finish();
rollback;
