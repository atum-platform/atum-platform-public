begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
insert into auth.users(id) values
 ('13100000-0000-4000-8000-000000000001'),('13100000-0000-4000-8000-000000000002');
insert into atum.account_memberships(user_id,status,email_verified) values
 ('13100000-0000-4000-8000-000000000001','active',true),('13100000-0000-4000-8000-000000000002','active',true);
insert into atum_private.proton_wallets(user_id,balance_protons,funded) values
 ('13100000-0000-4000-8000-000000000001',5000,true),('13100000-0000-4000-8000-000000000002',5000,true);
insert into atum_private.proton_trial_grants(user_id,amount_protons,subsidy_microcredits) values
 ('13100000-0000-4000-8000-000000000001',10000,1),('13100000-0000-4000-8000-000000000002',10000,1);
update atum_private.proton_commercial_settings set spending_enabled=true where singleton;
insert into atum.assistants(id,owner_user_id,identity_id,display_name) values
 ('13100000-0000-4000-8000-00000000000a','13100000-0000-4000-8000-000000000001','13100000-0000-4000-8000-00000000001a','Alice'),
 ('13100000-0000-4000-8000-00000000000b','13100000-0000-4000-8000-000000000001','13100000-0000-4000-8000-00000000001b','Bob'),
 ('13100000-0000-4000-8000-00000000000c','13100000-0000-4000-8000-000000000002','13100000-0000-4000-8000-00000000001c','Carol');
insert into atum_private.catalog_items(kind,id,title,summary,detail,glyph,accent,source,sort_order,state,updated_reason) values
 ('agent','test/shared-employee','{"en":"Employee","vi":"Nhân viên"}','{"vi":"Nhân viên"}',
 '{"description":{"vi":"Nhân viên"},"try_prompt":{"vi":"Viết"},"needs":[]}',
 'A','var(--atum-test)','{"type":"cloud_agent"}',100,'listed','hiring_fixture');
insert into atum_private.catalog_offers(id,kind,item_id,price_protons,version,active,updated_reason)
 values('13100000-0000-4000-8000-0000000000ff','agent','test/shared-employee',1000,1,true,'hiring_fixture');
insert into atum_private.catalog_offer_versions(offer_id,version,price_protons)
 values('13100000-0000-4000-8000-0000000000ff',1,1000);
create function pg_temp.hire(agent uuid, operation uuid, version integer default 1, consent boolean default true) returns jsonb
 language sql as $$ select atum.desktop_hire_agent('13100000-0000-4000-8000-000000000001',agent,
 '13100000-0000-4000-8000-0000000000ff',version,operation,consent); $$;
create function pg_temp.current_hire() returns atum_private.agent_hires language sql as $$
 select h from atum_private.agent_hires h where assistant_id='13100000-0000-4000-8000-00000000000a'; $$;
create function pg_temp.balance() returns numeric language sql as $$
 select balance_protons from atum_private.proton_wallets where user_id='13100000-0000-4000-8000-000000000001'; $$;

select ok(not atum_private.valid_model_policy('{"preferred":[{"kind":null,"id":"test"}],"requiredCapabilities":[]}'),'invalid reference kind fails closed');
select ok(not atum_private.valid_model_policy('{"preferred":[],"requiredCapabilities":["send-email"]}'),'metadata cannot introduce capabilities outside the declared model set');
select ok(atum_private.valid_model_policy('{"preferred":[{"kind":"family","id":"gemini"}],"requiredCapabilities":["text","tools"]}'),'model families and capabilities are distinct typed metadata');
select is(atum.publish_protected_catalog_revision('agent','test/shared-employee','PRIVATE employee v1',
 '{"preferred":[{"kind":"family","id":"gemini"}],"requiredCapabilities":["text","tools"]}'),1,'agent publishes to shared immutable revision store');
create temporary table hired as select pg_temp.hire('13100000-0000-4000-8000-00000000000a','13100000-0000-4000-8000-000000000101') result;
select throws_ok($q$select atum.resolve_training_task('13100000-0000-4000-8000-000000000001','13100000-0000-4000-8000-00000000001a','unbound')$q$,
 '42501','hire_task_required','hired work requires a server task pin before execution');
create temporary table pinned as select atum.desktop_start_agent_task('13100000-0000-4000-8000-000000000001',
 '13100000-0000-4000-8000-00000000000a','employee-task') descriptor;
select is((select descriptor->'skill_id' from pinned),'null'::jsonb,'ordinary hired-agent task needs no purchased skill');
select is((select count(*) from jsonb_object_keys((select descriptor from pinned))),5::bigint,'public descriptor remains small and contains no instructions');
select ok(not (select descriptor::text like '%PRIVATE%' from pinned),'private employee body never reaches launch response');
select is(atum.resolve_training_task('13100000-0000-4000-8000-000000000001','13100000-0000-4000-8000-00000000001a','employee-task')->>'instructions',
 E'<atum-agent>\nPRIVATE employee v1\n</atum-agent>\n\n','provider sees the pinned employee definition');
select is(atum.publish_protected_catalog_revision('agent','test/shared-employee','PRIVATE employee v2',
 '{"preferred":[{"kind":"model","id":"google/new-model"}],"requiredCapabilities":["text","tools"]}'),2,'definition update creates a new revision');
select is(atum.resolve_training_task('13100000-0000-4000-8000-000000000001','13100000-0000-4000-8000-00000000001a','employee-task')->>'instructions',
 E'<atum-agent>\nPRIVATE employee v1\n</atum-agent>\n\n','old task keeps a byte-stable prompt after updates');
select is((select r.model_policy->'preferred'->0->>'id' from atum_private.managed_execution_tasks t
 join atum_private.protected_catalog_revisions r on r.kind='agent' and r.item_id=t.agent_item_id and r.revision=t.agent_revision
 where t.id=(select (descriptor->>'task_id')::uuid from pinned)),'gemini','preference revision is pinned with the definition');
-- Exercise the real selector boundary and immutable route pins.
update atum.owner_managed_model_aliases set enabled=true where access_alias='nhat-thuc';
update atum.owner_managed_model_control set dispatch_enabled=true where singleton;
-- The migration intentionally does not activate operator-owned provider routes.
-- Make this test's approved privacy route explicit and roll it back afterward.
update atum.owner_managed_model_aliases set enabled=true,provider='openrouter',
 provider_model='google/gemini-2.5-flash',provider_route='google-vertex/global',updated_reason='shared_execution_fixture'
 where access_alias='binh-minh';
update atum.owner_managed_model_aliases set enabled=true,provider='openrouter',
 provider_model='deepseek/deepseek-v4-pro-0813',provider_route='together',updated_reason='shared_execution_fixture'
 where access_alias='nguyet-thuc';
insert into atum_private.managed_model_metadata(provider,model_id,family,capabilities)
 select provider,provider_model,'gemini',array['text','tools'] from atum.owner_managed_model_aliases where access_alias='binh-minh'
 on conflict(provider,model_id) do update set family=excluded.family,capabilities=excluded.capabilities;
create temporary table model_options as select atum.execution_model_options(
 '13100000-0000-4000-8000-000000000001','13100000-0000-4000-8000-00000000001a','employee-task',null,true) body;
update atum_private.proton_wallets set funded=false where user_id='13100000-0000-4000-8000-000000000001';
select is(atum.execution_model_options('13100000-0000-4000-8000-000000000001','13100000-0000-4000-8000-00000000001a','employee-task',null,false)->'denials'->>'nguyet-thuc',
 'funding_required','excluded funded tier keeps its actionable funding denial');
select is(atum.execution_model_options('13100000-0000-4000-8000-000000000001','13100000-0000-4000-8000-00000000001a','employee-task',null,false)->'denials'->>'nhat-thuc',
 'model_reserved','reserved model keeps its access denial');
update atum_private.proton_wallets set funded=true where user_id='13100000-0000-4000-8000-000000000001';
update atum.owner_managed_model_aliases set enabled=false where access_alias='binh-minh';
select is(atum.execution_model_options('13100000-0000-4000-8000-000000000001','13100000-0000-4000-8000-00000000001a','employee-task',null,false)->'denials'->>'binh-minh',
 'managed_model_disabled','disabled baseline does not masquerade as training failure');
update atum.owner_managed_model_aliases set enabled=true where access_alias='binh-minh';
select is((select body->'policies'->0->'preferred'->0->>'id' from model_options),'gemini','selection reads the pinned policy, not the newest publication');
select ok(not exists(select 1 from model_options,jsonb_array_elements(body->'candidates') c
 where c->'snapshot'->>'provider_route'<>'google-vertex/global'),'workspace privacy filters alternatives before preference ranking');
select ok(exists(select 1 from jsonb_array_elements(atum.execution_model_options(
 '13100000-0000-4000-8000-000000000001','13100000-0000-4000-8000-00000000001a','employee-task',null,false)->'candidates') c
 where c->>'alias'='nguyet-thuc'),'the alternative exists when workspace protection is not required');
create temporary table selected as select c candidate from model_options,jsonb_array_elements(body->'candidates') c where c->>'alias'='binh-minh';
create function pg_temp.reserve_execution(operation uuid) returns jsonb language sql as $$
 select atum.reserve_execution_turn('13100000-0000-4000-8000-000000000001',
 '13100000-0000-4000-8000-00000000001a','employee-task',null,operation,'binh-minh',
 (select candidate from selected),true,false); $$;
create temporary table reservation as select pg_temp.reserve_execution('13100000-0000-4000-8000-000000000201') body;
select ok(not exists(select 1 from selected,jsonb_object_keys((candidate->'snapshot')-'reservation_ttl_seconds') k
 where k not in
 (select attname from pg_attribute where attrelid='atum.owner_managed_reservations'::regclass and attnum>0 and not attisdropped)),
 'every pinned execution field belongs to the reservation contract');
select is(pg_temp.reserve_execution('13100000-0000-4000-8000-000000000201')->>'reservation_id',
 (select body->>'reservation_id' from reservation),'lost-response retry reuses the same route and reservation');
select is((select held_protons from atum_private.proton_usage_holds where reservation_id=(select (body->>'reservation_id')::uuid from reservation)),0::numeric,'waiting for a model still holds zero Protons');
select is(atum.authorize_execution_reservation('13100000-0000-4000-8000-000000000001',
 (select (body->>'reservation_id')::uuid from reservation),'binh-minh','13100000-0000-4000-8000-00000000001a','employee-task',null,true),
 'binh-minh','private task authorizes only its bound reservation');
select throws_ok($q$select atum.authorize_execution_reservation('13100000-0000-4000-8000-000000000001',
 (select (body->>'reservation_id')::uuid from reservation),'binh-minh',null,null,null,true)$q$,
 '42501','training_task_invalid','stripping all task headers cannot turn a private reservation into ordinary inference');
select throws_ok($q$select atum.authorize_execution_reservation('13100000-0000-4000-8000-000000000001',
 (select (body->>'reservation_id')::uuid from reservation),'binh-minh','13100000-0000-4000-8000-00000000001b','plain-task',null,true)$q$,
 '42501','training_task_invalid','a sibling employee cannot reuse this reservation');
select throws_ok($q$select atum.authorize_execution_reservation('13100000-0000-4000-8000-000000000001',
 (select (body->>'reservation_id')::uuid from reservation),'nhat-thuc','13100000-0000-4000-8000-00000000001a','employee-task',null,true)$q$,
 '22023','execution_route_changed','changing the selected tier cannot repin an existing conversation');
update atum.owner_managed_model_aliases set alias_version=alias_version||'-changed' where access_alias='binh-minh';
select throws_ok($q$select pg_temp.reserve_execution('13100000-0000-4000-8000-000000000202')$q$,
 '22023','execution_route_changed','a catalog edit requires a new task rather than silently switching an old conversation');
select is(atum.authorize_execution_reservation('13100000-0000-4000-8000-000000000001',
 (select (body->>'reservation_id')::uuid from reservation),'binh-minh','13100000-0000-4000-8000-00000000001a','employee-task',null,true),
 'binh-minh','already-reserved work retains its original route through recovery');
select is((select count(*) from atum_private.execution_model_pins where task_id=(select (descriptor->>'task_id')::uuid from pinned)),1::bigint,'one concrete model pin exists per conversation');
select ok(not has_function_privilege('authenticated','atum.reserve_execution_turn(uuid,uuid,text,uuid,uuid,text,jsonb,boolean,boolean)','EXECUTE'),'the renderer cannot supply arbitrary model snapshots');

-- Both paid capabilities compose through the same immutable task boundary.
insert into atum_private.catalog_items(kind,id,title,summary,detail,glyph,accent,source,sort_order,state,updated_reason)
 select 'skill','test/shared-training',title,summary,detail,'T',accent,'{"type":"cloud_skill"}',101,'listed','training_fixture'
 from atum_private.catalog_items where kind='agent' and id='test/shared-employee';
insert into atum_private.catalog_offers(id,kind,item_id,price_protons,version,active,updated_reason)
 values('13100000-0000-4000-8000-0000000000fe','skill','test/shared-training',0,1,true,'training_fixture');
insert into atum_private.catalog_offer_versions(offer_id,version,price_protons)
 values('13100000-0000-4000-8000-0000000000fe',1,0);
select atum.publish_protected_skill_revision('test/shared-training','PRIVATE training v1');
select atum.desktop_purchase_catalog_item('13100000-0000-4000-8000-000000000001',
 '13100000-0000-4000-8000-0000000000fe',1,'13100000-0000-4000-8000-000000000301','13100000-0000-4000-8000-00000000000a');
create temporary table compound as select atum.desktop_start_agent_task('13100000-0000-4000-8000-000000000001',
 '13100000-0000-4000-8000-00000000000a','compound-task','test/shared-training') descriptor;
select is(atum.resolve_training_task('13100000-0000-4000-8000-000000000001','13100000-0000-4000-8000-00000000001a','compound-task')->>'instructions',
 E'<atum-agent>\nPRIVATE employee v2\n</atum-agent>\n\nPRIVATE training v1','agent and per-employee training compose only at provider hydration');
select is(atum.desktop_start_agent_task('13100000-0000-4000-8000-000000000001','13100000-0000-4000-8000-00000000000a','compound-task'),
 (select descriptor from compound),'ordinary reopen preserves the existing selected training');
select atum.publish_protected_skill_revision('test/shared-training',repeat('x',16384));
select throws_ok($q$select atum.desktop_start_agent_task('13100000-0000-4000-8000-000000000001',
 '13100000-0000-4000-8000-00000000000a','oversized-compound','test/shared-training')$q$,
 '22023','instruction_budget_exceeded','combined source and framing must fit before a task is created');
select is((select count(*) from atum_private.managed_execution_tasks where conversation_id='oversized-compound'),0::bigint,'refused combination leaves no partial task');
select is(atum.resolve_training_task('13100000-0000-4000-8000-000000000001','13100000-0000-4000-8000-00000000001a','compound-task')->>'instructions',
 E'<atum-agent>\nPRIVATE employee v2\n</atum-agent>\n\nPRIVATE training v1','later skill publication cannot alter the existing combined prefix');
select atum.refund_catalog_purchase((select purchase_id from atum_private.catalog_entitlements
 where user_id='13100000-0000-4000-8000-000000000001' and assistant_id='13100000-0000-4000-8000-00000000000a' and item_id='test/shared-training'),'training_test_refund');
select throws_ok($q$select atum.resolve_training_task('13100000-0000-4000-8000-000000000001',
 '13100000-0000-4000-8000-00000000001a','compound-task')$q$,
 '42501','training_required','a training refund revokes combined execution while preserving the employee');
select lives_ok($q$select atum.authorize_agent_execution('13100000-0000-4000-8000-000000000001',
 '13100000-0000-4000-8000-00000000001a','employee-task')$q$,'a training refund does not revoke separately paid employment');

select atum.desktop_cancel_agent_hire('13100000-0000-4000-8000-000000000001',(pg_temp.current_hire()).id);
select lives_ok($q$select atum.authorize_agent_execution('13100000-0000-4000-8000-000000000001','13100000-0000-4000-8000-00000000001a','employee-task')$q$,'cancelled hire remains usable for its paid period');
update atum_private.agent_hires set period_start=now()-interval '2 months',period_end=now()-interval '1 month' where id=(pg_temp.current_hire()).id;
select throws_ok($q$select atum.authorize_agent_execution('13100000-0000-4000-8000-000000000001','13100000-0000-4000-8000-00000000001a','employee-task')$q$,
 '42501','hire_paused','expired paid period blocks reservation authority independently of cron');
select throws_ok($q$select atum.resolve_training_task('13100000-0000-4000-8000-000000000001','13100000-0000-4000-8000-00000000001a','employee-task')$q$,
 '42501','hire_paused','expired paid period blocks private provider hydration even with money in wallet');
select is(pg_temp.balance(),4000::numeric,'access rejection does not consume usage or employee fees');
select is((select identity_id::text from atum.assistants where id='13100000-0000-4000-8000-00000000000a'),'13100000-0000-4000-8000-00000000001a','lapse preserves employee identity');
select is(atum.resolve_training_task('13100000-0000-4000-8000-000000000001','13100000-0000-4000-8000-00000000001b','plain-task'),null::jsonb,'custom employee without private offering needs no subscription');
select throws_ok($q$select atum.resolve_training_task('13100000-0000-4000-8000-000000000002','13100000-0000-4000-8000-00000000001a','employee-task')$q$,
 '42501','denied','another customer cannot use the private agent');
select ok(not has_function_privilege('authenticated','atum.authorize_agent_execution(uuid,uuid,text,uuid)','EXECUTE'),'privileged authorization RPC cannot impersonate another account');
select ok(not has_table_privilege('authenticated','atum_private.protected_catalog_revisions','SELECT'),'shared private revision store remains inaccessible to clients');
select * from finish();
rollback;
