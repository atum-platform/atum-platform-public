begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(12);

-- A confirmed typing (sendChatAction) publish carries no Matrix event: it must succeed with a
-- NULL event ref and must refuse a ref. Every other method keeps the 0315 rule
-- (confirmed if and only if an event ref is present).

select ok(has_function_privilege('service_role','atum.bot_api_outbound_publish(uuid,uuid,uuid,text,bigint,text,text)','execute')
 and not has_function_privilege('authenticated','atum.bot_api_outbound_publish(uuid,uuid,uuid,text,bigint,text,text)','execute')
 and not has_function_privilege('anon','atum.bot_api_outbound_publish(uuid,uuid,uuid,text,bigint,text,text)','execute'),
 'replaced publish keeps service-role-only execute');

select is(atum.bot_api_app_register('00000000-0000-4000-8000-000000000002')->>'app_id','00000000-0000-4000-8000-000000000002','Moon Bot API app is registered');

-- 0652 gates new reservations on serving. As in 0315, activate only the
-- synthetic test bot inside this rolled-back transaction.
update atum_private.app_bots set state='active' where app_id='00000000-0000-4000-8000-000000000002';

-- Typing row A: confirmed with no event ref succeeds.
create temporary table t_a as select atum.bot_api_outbound_reserve('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000002',6261,'room-0626-a','sendChatAction','{"chat_id":6261,"action":"typing"}',repeat('a',64),'0626:a',3) item;
create temporary table t_a_lease as select atum.bot_api_outbound_lease('00000000-0000-4000-8000-000000000002',(select (item->>'outbound_id')::uuid from t_a),'p0626') item;
create temporary table t_a_pub as select atum.bot_api_outbound_publish('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000002',
 (select (item->>'outbound_id')::uuid from t_a),'p0626',(select (item->>'lease_fence')::bigint from t_a_lease),'confirmed',null) item;
select is((select item->>'state' from t_a_pub),'confirmed','sendChatAction confirmed with a NULL event ref succeeds');
select ok(not (select item?'message_id' from t_a_pub),'confirmed typing publish returns no message id');
select is((select state from atum_private.bot_api_outbound where id=(select (item->>'outbound_id')::uuid from t_a)),'confirmed','typing row is stored confirmed');
select is((select matrix_event_ref from atum_private.bot_api_outbound where id=(select (item->>'outbound_id')::uuid from t_a)),null::text,'confirmed typing row stores no event ref');

-- Typing row B: confirmed with an event ref is rejected, and the lease stays intact.
create temporary table t_b as select atum.bot_api_outbound_reserve('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000002',6262,'room-0626-b','sendChatAction','{"chat_id":6262,"action":"typing"}',repeat('b',64),'0626:b',3) item;
create temporary table t_b_lease as select atum.bot_api_outbound_lease('00000000-0000-4000-8000-000000000002',(select (item->>'outbound_id')::uuid from t_b),'p0626') item;
select throws_ok($$select atum.bot_api_outbound_publish('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000002',
 (select (item->>'outbound_id')::uuid from t_b),'p0626',(select (item->>'lease_fence')::bigint from t_b_lease),'confirmed','$typing-event')$$,
 '22023','bot_api_invalid','sendChatAction confirmed with an event ref is rejected');
select throws_ok($$select atum.bot_api_outbound_publish('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000002',
 (select (item->>'outbound_id')::uuid from t_b),'p0626',(select (item->>'lease_fence')::bigint from t_b_lease),'failed','$typing-event')$$,
 '22023','bot_api_invalid','sendChatAction failed with an event ref is still rejected');
select is((select state from atum_private.bot_api_outbound where id=(select (item->>'outbound_id')::uuid from t_b)),'leased','a rejected typing publish leaves the lease untouched');

-- Message row C: confirmed without an event ref is still rejected; with one it confirms.
create temporary table t_c as select atum.bot_api_outbound_reserve('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000002',6263,'room-0626-c','sendMessage','{"chat_id":6263,"text":"reply"}',repeat('c',64),'0626:c',3) item;
create temporary table t_c_lease as select atum.bot_api_outbound_lease('00000000-0000-4000-8000-000000000002',(select (item->>'outbound_id')::uuid from t_c),'p0626') item;
select throws_ok($$select atum.bot_api_outbound_publish('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000002',
 (select (item->>'outbound_id')::uuid from t_c),'p0626',(select (item->>'lease_fence')::bigint from t_c_lease),'confirmed',null)$$,
 '22023','bot_api_invalid','sendMessage confirmed without an event ref is still rejected');
select throws_ok($$select atum.bot_api_outbound_publish('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000002',
 (select (item->>'outbound_id')::uuid from t_c),'p0626',(select (item->>'lease_fence')::bigint from t_c_lease),'failed','$message-event')$$,
 '22023','bot_api_invalid','sendMessage non-confirmed with an event ref is still rejected');
select is(atum.bot_api_outbound_publish('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000002',
 (select (item->>'outbound_id')::uuid from t_c),'p0626',(select (item->>'lease_fence')::bigint from t_c_lease),'confirmed','$message-event')->>'state',
 'confirmed','sendMessage confirmed with an event ref still publishes');

select * from finish();
rollback;
