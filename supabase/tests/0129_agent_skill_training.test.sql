begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
insert into auth.users(id) values
 ('12900000-0000-4000-8000-000000000001'),('12900000-0000-4000-8000-000000000002');
insert into atum.account_memberships(user_id,status,email_verified) values
 ('12900000-0000-4000-8000-000000000001','active',true),('12900000-0000-4000-8000-000000000002','active',true);
insert into atum_private.proton_wallets(user_id,balance_protons,funded) values
 ('12900000-0000-4000-8000-000000000001',5000,true),('12900000-0000-4000-8000-000000000002',5000,true);
insert into atum_private.proton_trial_grants(user_id,amount_protons,subsidy_microcredits) values
 ('12900000-0000-4000-8000-000000000001',10000,1),('12900000-0000-4000-8000-000000000002',10000,1);
update atum_private.proton_commercial_settings set spending_enabled=true where singleton;
insert into atum.assistants(id,owner_user_id,identity_id,display_name) values
 ('12900000-0000-4000-8000-00000000000a','12900000-0000-4000-8000-000000000001','12900000-0000-4000-8000-00000000001a','Alice'),
 ('12900000-0000-4000-8000-00000000000b','12900000-0000-4000-8000-000000000001','12900000-0000-4000-8000-00000000001b','Bob'),
 ('12900000-0000-4000-8000-00000000000c','12900000-0000-4000-8000-000000000002','12900000-0000-4000-8000-00000000001c','Carol');
insert into atum_private.catalog_items(kind,id,title,summary,detail,glyph,accent,source,sort_order,updated_reason) values
 ('skill','test/training','{"en":"Training","vi":"Kỹ năng"}','{"en":"Training","vi":"Kỹ năng"}',
 '{"description":{"en":"Training","vi":"Kỹ năng"},"try_prompt":{"en":"Write","vi":"Viết"},"needs":[]}',
 'T','var(--atum-test)','{"type":"cloud_skill"}',100,'training_fixture');
update atum_private.catalog_items set state='listed' where kind='skill' and id='test/training';
insert into atum_private.catalog_offers(id,kind,item_id,price_protons,version,active,updated_reason)
 values('12900000-0000-4000-8000-0000000000ff','skill','test/training',1000,1,true,'training_fixture');
insert into atum_private.catalog_offer_versions(offer_id,version,price_protons)
 values('12900000-0000-4000-8000-0000000000ff',1,1000);
create function pg_temp.buy(agent uuid, operation uuid, version integer default 1) returns jsonb
 language sql as $$ select atum.desktop_purchase_catalog_item('12900000-0000-4000-8000-000000000001',
 '12900000-0000-4000-8000-0000000000ff',version,operation,agent); $$;
-- Since 0152 a denied target is recorded as the key's answer (the re-review's R5 class).
select is(pg_temp.buy(null,'12900000-0000-4000-8000-000000000109'),'{"outcome":"refused","reason":"denied"}'::jsonb,'skill requires an agent');
select is(pg_temp.buy('12900000-0000-4000-8000-00000000000c','12900000-0000-4000-8000-000000000108'),'{"outcome":"refused","reason":"denied"}'::jsonb,'cannot train a foreign agent');
create temporary table training_a as select pg_temp.buy('12900000-0000-4000-8000-00000000000a','12900000-0000-4000-8000-000000000101') result;
select is((select result->>'outcome' from training_a),'completed','first training completes');
select is((select result->'entitlement'->>'assistant_id' from training_a),'12900000-0000-4000-8000-00000000000a','grant names selected registered agent');
select is((select balance_protons from atum_private.proton_wallets where user_id='12900000-0000-4000-8000-000000000001'),4000::numeric,'one training debit');
select is(pg_temp.buy('12900000-0000-4000-8000-00000000000a','12900000-0000-4000-8000-000000000101')->'purchase'->>'id',(select result->'purchase'->>'id' from training_a),'replay returns the original purchase');
select throws_ok($q$select pg_temp.buy('12900000-0000-4000-8000-00000000000b','12900000-0000-4000-8000-000000000101')$q$,'22023','idempotency_conflict','retry key cannot target another employee');
select throws_ok($q$select pg_temp.buy('12900000-0000-4000-8000-00000000000a','12900000-0000-4000-8000-000000000101',2)$q$,'22023','idempotency_conflict','retry key binds offer version');
select is(pg_temp.buy('12900000-0000-4000-8000-00000000000a','12900000-0000-4000-8000-000000000102')->>'outcome','already_owned','same agent needs no second training');
select throws_ok($q$select pg_temp.buy('12900000-0000-4000-8000-00000000000b','12900000-0000-4000-8000-000000000102')$q$,'22023','idempotency_conflict','even no-charge outcomes bind retry intent');
select is(pg_temp.buy('12900000-0000-4000-8000-00000000000b','12900000-0000-4000-8000-000000000103')->>'outcome','completed','another employee buys another license');
select is((select balance_protons from atum_private.proton_wallets where user_id='12900000-0000-4000-8000-000000000001'),3000::numeric,'two employees spend twice');
select is((select count(*) from jsonb_array_elements(atum.desktop_catalog_entitlements('12900000-0000-4000-8000-000000000001')->'entitlements') e where e->>'id'='test/training'),2::bigint,'proof carries both scoped grants');
select atum.refund_catalog_purchase((select (result->'purchase'->>'id')::uuid from training_a),'training_test_refund');
select is((select state from atum_private.catalog_entitlements where assistant_id='12900000-0000-4000-8000-00000000000a'),'revoked','refund revokes only original employee');
select is((select state from atum_private.catalog_entitlements where assistant_id='12900000-0000-4000-8000-00000000000b'),'active','other employee retains training');
select is(pg_temp.buy('12900000-0000-4000-8000-00000000000a','12900000-0000-4000-8000-000000000101')->>'outcome','refunded','retry observes refund');
select is(pg_temp.buy('12900000-0000-4000-8000-00000000000a','12900000-0000-4000-8000-000000000102')->>'outcome','already_owned','old no-charge request never becomes a new debit');
select is(pg_temp.buy('12900000-0000-4000-8000-00000000000a','12900000-0000-4000-8000-000000000102')->'entitlement'->>'state','revoked','cached no-charge response reflects the revoked grant');
select is((select balance_protons from atum_private.proton_wallets where user_id='12900000-0000-4000-8000-000000000001'),4000::numeric,'refund once and retry spends nothing');
select ok(not has_function_privilege('authenticated','atum.desktop_purchase_catalog_item(uuid,uuid,integer,uuid,uuid)','EXECUTE'),'untrusted roles cannot call scoped purchase RPC directly');

-- The real cloud provider seam pins immutable content, but the launch API
-- and signed catalog carry public metadata only.
select is(atum.publish_protected_skill_revision('test/training','PRIVATE training revision one'),1,'first private revision');
select is(atum.publish_protected_skill_revision('test/training','PRIVATE training revision one'),1,'publication retry reuses the same immutable revision');
create temporary table pinned as select atum.desktop_start_training_task(
 '12900000-0000-4000-8000-000000000001','12900000-0000-4000-8000-00000000000b','task-one','test/training') as descriptor;
select is((select count(*) from jsonb_object_keys((select descriptor from pinned))),5::bigint,'task descriptor contains only five public fields');
select ok(not (select descriptor::text like '%PRIVATE%' from pinned),'launcher never receives private source');
select is(atum.resolve_training_task('12900000-0000-4000-8000-000000000001',
 '12900000-0000-4000-8000-00000000001b','task-one')->>'instructions','PRIVATE training revision one','trained provider request resolves source');
select is(atum.publish_protected_skill_revision('test/training','PRIVATE training revision two'),2,'publication appends a revision');
select is(atum.desktop_start_training_task('12900000-0000-4000-8000-000000000001',
 '12900000-0000-4000-8000-00000000000b','task-one','test/training')->>'task_id',
 (select descriptor->>'task_id' from pinned),'launch retry keeps original task pin');
select is(atum.resolve_training_task('12900000-0000-4000-8000-000000000001',
 '12900000-0000-4000-8000-00000000001b','task-one')->>'instructions','PRIVATE training revision one','old conversation remains byte stable after publication');
select atum.desktop_start_training_task('12900000-0000-4000-8000-000000000001',
 '12900000-0000-4000-8000-00000000000b','task-two','test/training');
select is(atum.resolve_training_task('12900000-0000-4000-8000-000000000001',
 '12900000-0000-4000-8000-00000000001b','task-two')->>'instructions','PRIVATE training revision two','new conversation uses latest approved revision');
select is(atum.resolve_training_task('12900000-0000-4000-8000-000000000001',
 '12900000-0000-4000-8000-00000000001b','auxiliary-title'),null::jsonb,'unbound auxiliary work does not inherit training');
select throws_ok($q$select atum.desktop_start_training_task('12900000-0000-4000-8000-000000000001',
 '12900000-0000-4000-8000-00000000000a','new-untrained-task','test/training')$q$,
 '42501','training_required','refunded employee cannot launch training');
select throws_ok($q$select atum.resolve_training_task('12900000-0000-4000-8000-000000000002',
 '12900000-0000-4000-8000-00000000001b','task-one')$q$,
 '42501','denied','foreign account cannot resolve private source');
select throws_ok($q$select atum.resolve_training_task('12900000-0000-4000-8000-000000000001',
 '12900000-0000-4000-8000-00000000001b','other-conversation',(select (descriptor->>'task_id')::uuid from pinned))$q$,
 '42501','training_task_invalid','opaque task cannot be transplanted to another conversation');
update atum_private.catalog_items set state='delisted' where kind='skill' and id='test/training';
select is(atum.resolve_training_task('12900000-0000-4000-8000-000000000001',
 '12900000-0000-4000-8000-00000000001b','task-one')->>'instructions','PRIVATE training revision one','delisting preserves existing rights');
select is((select e->>'delivery' from jsonb_array_elements(atum.desktop_catalog_entitlements(
 '12900000-0000-4000-8000-000000000001')->'catalog_owned') e where e->>'id'='test/training'), 'cloud','public proof identifies cloud delivery');
select atum.refund_catalog_purchase((select purchase_id from atum_private.catalog_entitlements
 where user_id='12900000-0000-4000-8000-000000000001' and assistant_id='12900000-0000-4000-8000-00000000000b' and item_id='test/training'), 'training_test_refund');
select throws_ok($q$select atum.resolve_training_task('12900000-0000-4000-8000-000000000001',
 '12900000-0000-4000-8000-00000000001b','task-one')$q$,
 '42501','training_required','every model request rechecks revoked grant');
select ok(not has_table_privilege('authenticated','atum_private.protected_catalog_revisions','SELECT'),'client cannot read private table');
select ok(not has_function_privilege('authenticated','atum.resolve_training_task(uuid,uuid,text,uuid)','EXECUTE'),'client cannot call private resolver');
select ok(not has_function_privilege('authenticated','atum.publish_protected_skill_revision(text,text)','EXECUTE'),'client cannot publish private revisions');
select is(atum.publish_protected_skill_revision('test/training',repeat('x',16384)),3,'maximum pilot instructions fit the reserved client token budget');
select throws_ok($q$select atum.publish_protected_skill_revision('test/training',repeat('x',16385))$q$,
 '23514',null,'oversized instructions cannot exceed the pilot budget');

select * from finish();
rollback;
