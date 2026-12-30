begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
delete from atum_private.cloud_dispatch_policy;
select to_regclass('public.o1_pre_0446') is not null as has_o1_snapshot \gset
\if :has_o1_snapshot
select is((select count(*) from public.o1_pre_0446 b join pg_proc p using(oid) where b.prosrc is distinct from case when p.proname='matrix_agent_create_finish' then
 (select prosrc from pg_proc where oid='atum_private.agent_management_pre_0446_finish(uuid,uuid,text,text,text)'::regprocedure) else p.prosrc end),0::bigint,
 'P4 ledger and legacy implementations preserved behind O1 routing');
\endif
\ir ../../scripts/cloud-file-test-fixture.sql
select is(atum.matrix_agent_profiles_v2(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
 '{"operation":"list"}',null),atum.matrix_agent_profiles(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
 '{"operation":"list"}'),'P4 list exact result with missing run');
select is(atum.matrix_agent_profiles_v2(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
 '{"operation":"read"}',gen_random_uuid()),atum.matrix_agent_profiles(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
 '{"operation":"read"}'),'P4 read exact result with unrelated run');
select is(atum.matrix_agent_profiles_v2(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
 '{"operation":"create"}',null),'{"error":"run_denied"}'::jsonb,'C5 missing run denied');
select is(atum.matrix_agent_profiles_v2(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
 '{"operation":"set_model"}',gen_random_uuid()),'{"error":"run_denied"}'::jsonb,'C6 unrelated run denied');
select is(atum.matrix_agent_profiles_v2(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
 '{"operation":"propose_retire"}',current_setting('f.invocation')::uuid),'{"error":"run_denied"}'::jsonb,
 'C7 a legacy run without sole-owner evidence fails closed');
select ok(not (select charging_enabled from atum_private.agent_management_policy),'B7 charging off');
select throws_ok('update atum_private.agent_management_policy set charging_enabled=true','23514',null,'charging cannot be activated in O1');
select ok(not has_function_privilege('service_role','atum_private.agent_management_pre_0446_finish(uuid,uuid,text,text,text)','execute'),'P1 private predecessor has no service-role bypass');
select ok(not has_function_privilege('service_role','atum_private.agent_management_confirm(uuid,uuid)','execute'),'B22 controller cannot consume');
select ok(not has_table_privilege('service_role','atum_private.agent_management_proposals','select'),'B22 agent transport cannot read proposals');
select ok(not has_table_privilege('authenticated','atum_private.agent_management_origins','select'),'private origins have no direct client access');
select ok(not exists(select 1 from information_schema.columns where table_schema='atum_private'
 and table_name in ('agent_management_proposals','agent_management_actions','agent_management_log')
 and column_name in ('agent','run_id','room_id','home_id','origin')),'R2-1 shared records have no origin fields');
select is(atum_private.agent_management_confirm(current_setting('f.owner')::uuid,gen_random_uuid()),'{"error":"missing"}'::jsonb,'unknown proposal fails closed');
select is((select count(*) from atum_private.agent_management_origins where refusal='run_denied'),3::bigint,'refusals recorded privately');


create function pg_temp.profile_parity(input jsonb) returns boolean language plpgsql as $fn$
declare before_result jsonb;after_result jsonb;
begin
 begin
  before_result:=atum_private.agent_profiles_pre_0446(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,input,null,false);
  raise exception 'rollback_fixture' using errcode='P0446';
 exception when sqlstate 'P0446' then null;end;
 begin
  after_result:=atum.matrix_agent_profiles_v2(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,input,null);
  raise exception 'rollback_fixture' using errcode='P0446';
 exception when sqlstate 'P0446' then null;end;
 return before_result is not distinct from after_result;
end $fn$;
select ok(pg_temp.profile_parity(v),'P4 identical branch '||v::text) from (values
 ('{"operation":"list"}'::jsonb),('{"operation":"list","target":"44600000-0000-4000-8000-000000000001"}'),
 ('{"operation":"read"}'),('{"operation":"read","target":"44600000-0000-4000-8000-000000000001"}'),
 ('{"operation":"read","soul":"invalid"}'),('{"operation":"update"}'),
 ('{"operation":"update","expectedDefinitionRevision":0,"expectedIdentityRevision":1,"soul":"parity"}'),
 ('{"operation":"update","expectedDefinitionRevision":999,"expectedIdentityRevision":1,"soul":"stale"}')
) inputs(v);
create temp table actor_before as select definition_revision,identity_revision from atum.assistants where principal=current_setting('f.agent')::uuid;
create temp table money_before as select count(*) n from ledger.operations;
insert into atum_private.cloud_group_event_invocations(room,event,agent,invocation)
 select room,event,agent,gen_random_uuid() from atum.matrix_invocations where fence=current_setting('f.invocation')::uuid;
insert into atum_private.cloud_group_runs(invocation,room,event,owner,agent,profile_claimed,invocation_profile,claim_epoch)
 select g.invocation,i.room,i.event,i.owner,i.agent,'full','full',1
 from atum.matrix_invocations i join atum_private.cloud_group_event_invocations g using(room,event,agent)
 where i.fence=current_setting('f.invocation')::uuid;
update atum.matrix_invocations i set cloud_group_invocation=g.invocation
 from atum_private.cloud_group_event_invocations g where (i.room,i.event,i.agent)=(g.room,g.event,g.agent);
insert into atum_private.cloud_agent_queue(owner_principal,agent_principal,source,room_id,event_id,request_hash,sender_device,
 origin_kind,origin_device_service,origin_assertion_hash,state,taken_lease_generation,taken_lease_token_hash,taken_at,invocation_id,dispatched)
 select owner,agent,'matrix',room,event,request_hash,sender_device,'device',gen_random_uuid(),repeat('a',43),'taken',1,repeat('a',43),clock_timestamp(),fence,true
 from atum.matrix_invocations where fence=current_setting('f.invocation')::uuid;
select ok(atum_private.agent_management_run(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
 current_setting('f.executor')::uuid,current_setting('f.invocation')::uuid),'owner-device full-room live witness admitted');
create temp table create_input as select jsonb_build_object('operation','create','requestId','44600000-0000-4000-8000-000000000010',
 'displayName','O1 researcher','definition','{"schema_version":1,"soul":"Research","model_alias":"nguyet-thuc","reasoning":null,"skills":[]}'::jsonb) v;
create temp table create_result as select atum.matrix_agent_profiles_v2(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
 (select v from create_input),current_setting('f.invocation')::uuid) v;
select is((select v->>'status' from create_result),'provisioning','C5 free create begins through native reservation');
select is(atum.matrix_agent_profiles_v2(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
 (select v from create_input),current_setting('f.invocation')::uuid),(select v from create_result),'free begin retries under same request');
-- Simulate a free request bound by the pre-fix legacy entry. The authoritative
-- replay must repair its missing definition/audit before returning completion.
select atum_private.agent_management_pre_0446_finish(current_setting('f.owner')::uuid,
 '44600000-0000-4000-8000-000000000010','https://authority.test/','o1-researcher',
 '@'||(select v#>>'{creation,username}' from create_result)||':authority.test');
select is((select a.definition_revision from atum.assistants a join atum_private.matrix_agent_create_requests q on q.agent=a.principal
 where q.request='44600000-0000-4000-8000-000000000010'),0::bigint,'P1 pre-fix bound free fixture lacks definition');
select is((select count(*) from atum_private.agent_management_log where request_id='44600000-0000-4000-8000-000000000010'),0::bigint,'P1 pre-fix bound free fixture lacks audit');
create temp table free_finish as select atum.matrix_agent_create_finish(current_setting('f.owner')::uuid,
 '44600000-0000-4000-8000-000000000010','https://authority.test/','o1-researcher',
 '@'||(select v#>>'{creation,username}' from create_result)||':authority.test') v;
select is((select v->>'status' from free_finish),'finished','free finish binds definition atomically');
select set_config('o1.target',(select agent::text from atum_private.matrix_agent_create_requests
 where owner=current_setting('f.owner')::uuid and request='44600000-0000-4000-8000-000000000010'),true);
select is((select definition->>'soul' from atum_private.assistant_definitions d join atum.assistants a on a.id=d.assistant_id
 where a.principal=current_setting('o1.target')::uuid),'Research','free agent has requested canonical definition');
select is(atum.matrix_agent_create_finish(current_setting('f.owner')::uuid,
 '44600000-0000-4000-8000-000000000010','https://authority.test/','o1-researcher',
 '@'||(select v#>>'{creation,username}' from create_result)||':authority.test')->>'status','finished','legacy entry routes O1 free replay');
select is((select definition_revision from atum.assistants where principal=current_setting('o1.target')::uuid),1::bigint,'free replay applies definition once');
select is((select count(*) from atum_private.agent_management_log where request_id='44600000-0000-4000-8000-000000000010' and operation='create'),1::bigint,'free replay audits once');
create temp table definition_before as select * from atum.assistants where principal=current_setting('o1.target')::uuid;
select is(atum.matrix_agent_profiles_v2(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
 jsonb_build_object('operation','set_model','target',current_setting('o1.target'),
 'expectedDefinitionRevision',(select definition_revision from definition_before),
 'expectedIdentityRevision',(select identity_revision from definition_before),'modelAlias','nhat-thuc'),
 current_setting('f.invocation')::uuid)->>'effective','next_turn','C6 model update uses native CAS');
select is(atum.matrix_agent_profiles_v2(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
 jsonb_build_object('operation','set_skills','target',a.principal,'expectedDefinitionRevision',a.definition_revision,
 'expectedIdentityRevision',a.identity_revision,'skills','[]'::jsonb),current_setting('f.invocation')::uuid)->>'effective',
 'next_session','C6 owned skills use next-session boundary') from atum.assistants a where principal=current_setting('o1.target')::uuid;
select is(atum.matrix_agent_profiles_v2(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
 jsonb_build_object('operation','set_tools','target',a.principal,'expectedDefinitionRevision',a.definition_revision,
 'expectedIdentityRevision',a.identity_revision,'tools','["terminal"]'::jsonb),current_setting('f.invocation')::uuid)->>'effective',
 'next_session','C6 tool overlay uses next-session boundary') from atum.assistants a where principal=current_setting('o1.target')::uuid;
select is(atum.agent_management_definition_settings(current_setting('f.owner')::uuid,current_setting('o1.target')::uuid)->'tools',
 '["terminal"]'::jsonb,'host can hydrate next-session tools through narrow getter');
select is(atum.matrix_agent_profiles_v2(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
 jsonb_build_object('operation','propose_retire','target',current_setting('o1.target'),
 'expectedDefinitionRevision',(select definition_revision from atum.assistants where principal=current_setting('o1.target')::uuid),
 'expectedIdentityRevision',(select identity_revision from definition_before),'requestId',gen_random_uuid()),
 current_setting('f.invocation')::uuid)->>'status','confirmation_required','C7 retire produces a proposal');
select is((select status from atum.assistants where principal=current_setting('o1.target')::uuid),'active','B15 retire proposal leaves agent active');
select is((select count(*) from ledger.operations),(select n from money_before),'B7/B15 ledger diff zero after free create and definitions');
select is(atum.matrix_agent_profiles_v2(current_setting('f.owner')::uuid,current_setting('o1.target')::uuid,
 '{"operation":"set_model"}',current_setting('f.invocation')::uuid),'{"error":"denied"}'::jsonb,'non-main cannot use main run');

create temp table paid_input as select (select v from create_input)||jsonb_build_object('displayName','O1 paid researcher',
 'requestId','44600000-0000-4000-8000-000000000011') v;
create temp table paid_result as select atum.matrix_agent_profiles_v2(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
 (select v from paid_input),current_setting('f.invocation')::uuid) v;
select is((select v->>'status' from paid_result),'confirmation_required','third create proposes exact quote');
select is((select count(*) from atum_private.matrix_agent_create_requests where request='44600000-0000-4000-8000-000000000011'),0::bigint,
 'paid refusal does not consume lifetime request quota');
select is((select quote->>'amountMicroProtons' from atum_private.agent_management_proposals where id=(select (v->>'proposalId')::uuid from paid_result)),
 '60000000000','proposal quotes the unchanged 0314 amount');
-- Even a legacy reservation reusing an O1 proposal ID must await confirmation.
select atum.matrix_agent_create_begin(current_setting('f.owner')::uuid,
 '44600000-0000-4000-8000-000000000011','O1 paid researcher',true);
select is(atum.matrix_agent_create_finish(current_setting('f.owner')::uuid,
 '44600000-0000-4000-8000-000000000011','https://authority.test/','o1-paid-researcher',
 '@'||(select username from atum_private.matrix_agent_create_requests where request='44600000-0000-4000-8000-000000000011')||':authority.test'),
 '{"error":"missing"}'::jsonb,'P1 pending O1 proposal cannot finish through a legacy reservation');
select is((select agent from atum_private.matrix_agent_create_requests where request='44600000-0000-4000-8000-000000000011'),null::uuid,'P1 unconfirmed O1 request stays unbound');
-- Test-only activation in a rollback-only synthetic DB. Production's constraint
-- remains false and there is no privileged human-session caller in this slice.
alter table atum_private.agent_management_policy drop constraint agent_management_policy_charging_enabled_check;
update atum_private.agent_management_policy set charging_enabled=true;
create temp table confirmation as select atum_private.agent_management_confirm(current_setting('f.owner')::uuid,
 (select (v->>'proposalId')::uuid from paid_result)) v;
select is((select v->>'status' from confirmation),'authorised','confirmation writes durable quote-bound action');
select is(atum_private.agent_management_confirm(current_setting('f.owner')::uuid,(select (v->>'proposalId')::uuid from paid_result))->>'requestId',
 '44600000-0000-4000-8000-000000000011','second confirmation consumes the same request');
select throws_ok('update atum_private.agent_hire_policy set free_agents=3','P0001','hire_policy_busy','B25 open action pins policy');
select throws_ok($q$update atum_private.agent_management_actions set quote='{}'$q$,'P0001','management_immutable','authorised quote immutable');
select ledger.charge(current_setting('f.owner')::uuid,(ledger.balances(current_setting('f.owner')::uuid)->>'available')::bigint-1,
 'agent_hire','fixture-drain','o1-fixture-drain');
create temp table paid_finish as select atum.agent_management_create_finish(current_setting('f.owner')::uuid,
 '44600000-0000-4000-8000-000000000011','https://authority.test/','o1-paid-researcher',
 '@'||(select v#>>'{creation,username}' from confirmation)||':authority.test') v;
select is((select v from paid_finish),'{"error":"awaiting_funds"}'::jsonb,'wallet spent after confirm waits for funds');
select is((select agent from atum_private.matrix_agent_create_requests where request='44600000-0000-4000-8000-000000000011'),null::uuid,
 'short balance savepoint rolled back binding');
select ledger.grant_promo(current_setting('f.owner')::uuid,60000000000,'test-wallet','o1-fixture-topup');
select is(atum.agent_management_create_finish(current_setting('f.owner')::uuid,
 '44600000-0000-4000-8000-000000000011','https://authority.test/','o1-paid-researcher',
 '@'||(select v#>>'{creation,username}' from confirmation)||':authority.test')->>'status','finished','same finish resumes after topup');
select is((select charged_micro_protons from atum_private.agent_management_actions where request_id='44600000-0000-4000-8000-000000000011'),
 60000000000::bigint,'exact confirmed amount charged');
select is(atum.agent_management_create_finish(current_setting('f.owner')::uuid,
 '44600000-0000-4000-8000-000000000011','https://authority.test/','o1-paid-researcher',
 '@'||(select v#>>'{creation,username}' from confirmation)||':authority.test')->>'status','finished','lost-answer finish replays');
select is(atum.matrix_agent_create_finish(current_setting('f.owner')::uuid,
 '44600000-0000-4000-8000-000000000011','https://authority.test/','o1-paid-researcher',
 '@'||(select v#>>'{creation,username}' from confirmation)||':authority.test')->>'status','finished','legacy entry routes paid replay');
select is((select a.definition_revision from atum.assistants a join atum_private.matrix_agent_create_requests q on q.agent=a.principal
 where q.request='44600000-0000-4000-8000-000000000011'),1::bigint,'paid replay applies definition once');
select is((select count(*) from atum_private.agent_management_log where request_id='44600000-0000-4000-8000-000000000011' and operation='create'),1::bigint,'paid replay audits once');
select is((select count(*) from ledger.operations where kind='agent_hire' and idempotency_key=
 'seat-hire:'||current_setting('f.owner')||':44600000-0000-4000-8000-000000000011'),1::bigint,'B7 one hire charge per request');
select is((select count(*) from ledger.operations)-(select n from money_before),3::bigint,
 'ledger diff is fixture drain, fixture topup, one hire only');

select ledger.grant_promo(current_setting('f.owner')::uuid,60000000000,'test-wallet','o1-terms-fixture-topup');
create temp table terms_proposal as select atum.matrix_agent_profiles_v2(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
 (select v from create_input)||jsonb_build_object('displayName','O1 changed terms','requestId','44600000-0000-4000-8000-000000000012'),
 current_setting('f.invocation')::uuid) v;
create temp table terms_confirmation as select atum_private.agent_management_confirm(current_setting('f.owner')::uuid,
 (select (v->>'proposalId')::uuid from terms_proposal)) v;
select is((select v->>'status' from terms_confirmation),'authorised','terms fixture authorised');
alter table atum_private.agent_hire_policy disable trigger agent_management_price_guard;
alter table atum_private.agent_hire_policy drop constraint agent_hire_policy_price_micro_protons_check;
update atum_private.agent_hire_policy set price_micro_protons=60000000001;
create temp table terms_money as select count(*) n from ledger.operations;
select is(atum.agent_management_create_finish(current_setting('f.owner')::uuid,
 '44600000-0000-4000-8000-000000000012','https://authority.test/','o1-terms',
 '@'||(select v#>>'{creation,username}' from terms_confirmation)||':authority.test'),'{"error":"terms_changed"}'::jsonb,
 'B25 changed policy with guard disabled voids paid finish');
select is((select agent from atum_private.matrix_agent_create_requests where request='44600000-0000-4000-8000-000000000012'),null::uuid,
 'terms mismatch binds nothing');
select is((select count(*) from ledger.operations),(select n from terms_money),'terms mismatch debits nothing');
update atum_private.agent_hire_policy set price_micro_protons=60000000000;
alter table atum_private.agent_hire_policy enable trigger agent_management_price_guard;
create temp table expired_proposal as with inserted as (insert into atum_private.agent_management_proposals(owner,owner_kind,requester,visibility,operation,intent,quote,request_id,created_at,expires_at)
 select current_setting('f.owner')::uuid,'person',current_setting('f.owner')::uuid,'requester','create','{}',
  quote,'44600000-0000-4000-8000-000000000013','2026-01-01T00:00:00Z','2026-01-02T00:00:00Z'
 from atum_private.agent_management_proposals where id=(select (v->>'proposalId')::uuid from terms_proposal) returning *) select * from inserted;
insert into atum_private.agent_management_actions(owner,request_id,proposal_id,quote,definition_digest,confirmed_by,confirmed_at,expires_at)
 select owner,request_id,id,quote,repeat('a',64),requester,created_at,expires_at from expired_proposal;
select is(atum.agent_management_create_finish(current_setting('f.owner')::uuid,
 '44600000-0000-4000-8000-000000000013','https://authority.test/','late','@late:authority.test'),'{"error":"expired"}'::jsonb,
 'B25 late finish expires before binding');
select is((select count(*) from ledger.operations),(select n from terms_money),'expired action debits nothing');

create temp table opens_free_proposal as select atum.matrix_agent_profiles_v2(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
 (select v from create_input)||jsonb_build_object('displayName','O1 free at finish','requestId','44600000-0000-4000-8000-000000000014'),
 current_setting('f.invocation')::uuid) v;
create temp table opens_free_confirmation as select atum_private.agent_management_confirm(current_setting('f.owner')::uuid,
 (select (v->>'proposalId')::uuid from opens_free_proposal)) v;
select is((select v->>'status' from opens_free_confirmation),'authorised','a paid action can become free before finish');
create temp table before_retire_money as select count(*) n from ledger.operations;
select is(atum_private.agent_management_confirm(current_setting('f.owner')::uuid,
 (select id from atum_private.agent_management_proposals where operation='propose_retire' and state='pending' limit 1))->>'status',
 'retired','human-only retire consumption uses canonical retirement');
select is(atum_private.agent_management_confirm(current_setting('f.owner')::uuid,
 (select id from atum_private.agent_management_proposals where operation='propose_retire' limit 1))->>'status',
 'retired','duplicate retire confirmation replays');
create temp table second_retire_proposal as select atum.matrix_agent_profiles_v2(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
 jsonb_build_object('operation','propose_retire','target',a.principal,'expectedDefinitionRevision',a.definition_revision,
 'expectedIdentityRevision',a.identity_revision,'requestId',gen_random_uuid()),current_setting('f.invocation')::uuid) v
 from atum.assistants a join atum_private.matrix_agent_create_requests q on q.agent=a.principal
 where q.request='44600000-0000-4000-8000-000000000011';
select is(atum_private.agent_management_confirm(current_setting('f.owner')::uuid,
 (select (v->>'proposalId')::uuid from second_retire_proposal))->>'status','retired','paid agent retires with human confirmation');
select is((select count(*) from ledger.operations),(select n from before_retire_money),'B15 retire makes no refund or debit');
-- Reviewer reproduction. The action has terms_changed, then retirement opens
-- a free place. The legacy entry must still refuse to bind that request.
select is(atum.matrix_agent_create_finish(current_setting('f.owner')::uuid,
 '44600000-0000-4000-8000-000000000012','https://authority.test/','o1-terms',
 '@'||(select v#>>'{creation,username}' from terms_confirmation)||':authority.test'),'{"error":"terms_changed"}'::jsonb,
 'P1 legacy finish cannot bypass terms_changed after a free place opens');
select is((select agent from atum_private.matrix_agent_create_requests where request='44600000-0000-4000-8000-000000000012'),null::uuid,'P1 legacy bypass leaves request unbound');
select is((select count(*) from atum_private.agent_management_log where request_id='44600000-0000-4000-8000-000000000012'),0::bigint,'P1 refused bypass has no create audit');
select is(atum.agent_management_create_finish(current_setting('f.owner')::uuid,
 '44600000-0000-4000-8000-000000000014','https://authority.test/','o1-now-free',
 '@'||(select v#>>'{creation,username}' from opens_free_confirmation)||':authority.test')->>'status','finished',
 'free place opened before finish');
select is((select charged_micro_protons from atum_private.agent_management_actions where request_id='44600000-0000-4000-8000-000000000014'),
 0::bigint,'B25 action records free outcome');
select is((select count(*) from ledger.operations),(select n from before_retire_money),'free-at-finish action has no money movement');

select is(atum.matrix_agent_profiles_v2(gen_random_uuid(),current_setting('f.agent')::uuid,
 '{"operation":"set_model"}',current_setting('f.invocation')::uuid),'{"error":"denied"}'::jsonb,'foreign owner cannot manage');
update atum.matrix_invocations set expires_at=clock_timestamp()-interval '1 second' where fence=current_setting('f.invocation')::uuid;
select is(atum.matrix_agent_profiles_v2(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
 '{"operation":"set_model"}',current_setting('f.invocation')::uuid),'{"error":"run_denied"}'::jsonb,'expired run refused');
select ok(pg_temp.profile_parity('{"operation":"read"}'),'P4 expired run leaves existing read unchanged');
update atum.matrix_invocations set expires_at=clock_timestamp()+interval '1 hour' where fence=current_setting('f.invocation')::uuid;
update atum_private.cloud_group_runs set invocation_profile='reply_only';
select is(atum.matrix_agent_profiles_v2(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
 '{"operation":"set_model"}',current_setting('f.invocation')::uuid),'{"error":"run_denied"}'::jsonb,'group reply-only refused');
select is(atum.matrix_agent_profiles_v2(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
 '{"operation":"list"}',current_setting('f.invocation')::uuid),atum.matrix_agent_profiles(current_setting('f.owner')::uuid,
 current_setting('f.agent')::uuid,'{"operation":"list"}'),'P4 existing list identical in refused group run');
select is((select jsonb_build_array(definition_revision,identity_revision) from atum.assistants where principal=current_setting('f.agent')::uuid),
 (select jsonb_build_array(definition_revision,identity_revision) from actor_before),'P3 platform management preserves acting definition and identity revisions');

-- A listed Marketplace agent proposal carries the existing calendar-month terms.
insert into atum_private.catalog_items(kind,id,title,summary,detail,glyph,accent,source,sort_order,state,updated_reason) values
 ('agent','test/o1-employee','{"en":"Employee","vi":"Nhân viên"}','{"vi":"Nhân viên"}',
 '{"description":{"vi":"Nhân viên"},"try_prompt":{"vi":"Viết"},"needs":[]}',
 'A','var(--atum-test)','{"type":"cloud_agent"}',100,'listed','o1_fixture');
insert into atum_private.catalog_offers(id,kind,item_id,price_protons,version,active,updated_reason)
 values('44600000-0000-4000-8000-000000000020','agent','test/o1-employee',1000,1,true,'o1_fixture');
update atum_private.cloud_group_runs set invocation_profile='full';
create temp table marketplace_proposal as select atum.matrix_agent_profiles_v2(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
 '{"operation":"propose_hire","requestId":"44600000-0000-4000-8000-000000000021","offerId":"44600000-0000-4000-8000-000000000020","offerVersion":1}',
 current_setting('f.invocation')::uuid) v;
select is((select v->>'status' from marketplace_proposal),'confirmation_required','C7 listed Marketplace offer produces a proposal');
select is((select quote->>'billingInterval' from atum_private.agent_management_proposals where id=(select (v->>'proposalId')::uuid from marketplace_proposal)),
 'month','Marketplace keeps existing calendar-month period');
insert into atum_private.cloud_invocation_stops(invocation,owner) values(current_setting('f.invocation')::uuid,current_setting('f.owner')::uuid);
select is(atum.matrix_agent_profiles_v2(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
 '{"operation":"set_model"}',current_setting('f.invocation')::uuid),'{"error":"run_denied"}'::jsonb,'stopped run refused before it completes');
select ok(pg_temp.profile_parity('{"operation":"list"}'),'P4 existing operations unchanged for stopped run');
create function pg_temp.finish_parity(request uuid, issuer text, mas text, mx text) returns boolean language plpgsql as $fn$
declare before_result jsonb;after_result jsonb;
begin
 begin
  before_result:=atum_private.agent_management_pre_0446_finish(current_setting('f.owner')::uuid,request,issuer,mas,mx);
  raise exception 'rollback_fixture' using errcode='P0446';
 exception when sqlstate 'P0446' then null;
 when others then before_result:=jsonb_build_object('code',sqlstate,'message',sqlerrm);end;
 begin
  after_result:=atum.matrix_agent_create_finish(current_setting('f.owner')::uuid,request,issuer,mas,mx);
  raise exception 'rollback_fixture' using errcode='P0446';
 exception when sqlstate 'P0446' then null;
 when others then after_result:=jsonb_build_object('code',sqlstate,'message',sqlerrm);end;
 -- Each rolled-back first creation allocates fresh UUIDs and random marks.
 if before_result ? 'agent' and after_result ? 'agent' then
  before_result:=jsonb_set(before_result,'{agent}',(before_result->'agent')-array['id','principal','identity_id','mark_color','mark_shape']);
  after_result:=jsonb_set(after_result,'{agent}',(after_result->'agent')-array['id','principal','identity_id','mark_color','mark_shape']);
 end if;
 return before_result is not distinct from after_result;
end $fn$;
select ok(pg_temp.finish_parity(gen_random_uuid(),'https://authority.test/','missing','@missing:authority.test'),'P4 legacy-only missing request parity');
create temp table legacy_begin as select atum.matrix_agent_create_begin(current_setting('f.owner')::uuid,
 '44600000-0000-4000-8000-000000000030','Legacy parity',true) v;
select ok(pg_temp.finish_parity('44600000-0000-4000-8000-000000000030','https://authority.test/','legacy',
 '@'||(select v->>'username' from legacy_begin)||':authority.test'),'P4 legacy-only first finish parity');
select atum.matrix_agent_create_finish(current_setting('f.owner')::uuid,'44600000-0000-4000-8000-000000000030',
 'https://authority.test/','legacy','@'||(select v->>'username' from legacy_begin)||':authority.test');
select ok(pg_temp.finish_parity('44600000-0000-4000-8000-000000000030','https://authority.test/','legacy',
 '@'||(select v->>'username' from legacy_begin)||':authority.test'),'P4 legacy-only bound replay parity');
select ok(pg_temp.finish_parity('44600000-0000-4000-8000-000000000030','https://authority.test/','wrong','@wrong:authority.test'),'P4 legacy-only binding conflict parity');
select * from finish();
rollback;
