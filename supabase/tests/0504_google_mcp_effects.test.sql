\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir fixtures/0465_hermes_chats.seed.sql
-- Real owner facts/runtime/placement functions; no mocked authorization.
insert into atum_private.human_matrix_users(principal,issuer,mas_user,matrix_user)
 values(current_setting('ch.owner')::uuid,'https://chats.invalid','CHATOWNER','@owner:chats.invalid') on conflict do nothing;
insert into atum_private.agent_runtime_placement_hosts(computer,capacity,image,home_root,credential_binding)
 values('46500000-0000-4000-8000-000000000003',10,'hermes:test','/agents','opaque');
insert into atum_private.agent_runtime_placements(agent,owner,computer,disclosure_version,state,room_id)
 values(current_setting('ch.agent')::uuid,current_setting('ch.owner')::uuid,'46500000-0000-4000-8000-000000000003',1,'active','!owner:test');
create function pg_temp.effect(ev text,pos bigint,op uuid default null,d text default repeat('a',64),room text default '!owner:test')
returns jsonb language sql as $$
 select atum.google_mcp_effect(current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,1,'google:gmail',d,
 room,ev,pos,100,op,'{"action":"send_email","body":"exact draft"}',repeat('b',64)) $$;
select set_config('test.op',pg_temp.effect('$proposal',90)->>'operationId',true);
select is((select state from atum_private.google_mcp_effects where operation_id=current_setting('test.op')::uuid),'proposed','proposal durable');
select throws_ok($$select pg_temp.effect('$proposal',90)$$,'P0001','owner_turn_required','proposal replay denied');
select throws_ok($$select pg_temp.effect('$pre-registered',99,current_setting('test.op')::uuid)$$,'P0001','owner_turn_required','pre-registered confirmation denied');
select throws_ok($$select pg_temp.effect('$confirm',110,current_setting('test.op')::uuid,repeat('b',64))$$,'P0001','owner_turn_required','changed payload denied');
select throws_ok($$select pg_temp.effect('$confirm',110,current_setting('test.op')::uuid,repeat('a',64),'!foreign:test')$$,'P0001','owner_turn_required','foreign room denied');
select throws_ok($$select pg_temp.effect('$confirm',110,current_setting('test.op')::uuid)$$,'P0001','owner_turn_required','undelivered card plus typed yes cannot confirm');
select ok(not atum.google_mcp_owner_decide(current_setting('ch.owner')::uuid,current_setting('test.op')::uuid,repeat('f',64),'approve',null),'wrong draft digest cannot approve');
select ok(atum.google_mcp_owner_decide(current_setting('ch.owner')::uuid,current_setting('test.op')::uuid,
 (select draft_digest from atum_private.google_mcp_effects where operation_id=current_setting('test.op')::uuid),'delivered',100),'card delivery bound to exact digest');
select ok(not atum.google_mcp_owner_decide(current_setting('ch.owner')::uuid,current_setting('test.op')::uuid,
 (select draft_digest from atum_private.google_mcp_effects where operation_id=current_setting('test.op')::uuid),'delivered',105),'delivery is single-use');
select is(pg_temp.effect('$confirm',110,current_setting('test.op')::uuid)->>'dispatch','true','later same-payload confirmation consumes once');
select is(pg_temp.effect('$confirm',110,current_setting('test.op')::uuid)->>'error','outcome_unknown','lost dispatch reply never retries');
select ok(atum.google_mcp_effect_finish(current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,current_setting('test.op')::uuid,null),'ambiguous provider response durable');
select is(pg_temp.effect('$confirm',110,current_setting('test.op')::uuid)->>'error','outcome_unknown','unknown stays terminal');
select set_config('test.op2',pg_temp.effect('$proposal2',120)->>'operationId',true);
update atum_private.google_mcp_effects set created_at=now()-interval '25 hours' where operation_id=current_setting('test.op2')::uuid;
select throws_ok($$select pg_temp.effect('$late',130,current_setting('test.op2')::uuid)$$,'P0001','owner_turn_required','stale proposal denied');
select throws_ok($$select atum.google_mcp_effect('46500000-0000-4000-8000-000000000099',current_setting('ch.agent')::uuid,1,'google:gmail',repeat('a',64),'!owner:test','$foreign',200,200,null,'{}',repeat('b',64))$$,'P0001','owner_turn_required','cross-owner denied');
select ok(not atum.google_mcp_owner_decide(current_setting('ch.owner')::uuid,current_setting('test.op2')::uuid,
 (select draft_digest from atum_private.google_mcp_effects where operation_id=current_setting('test.op2')::uuid),'approve',null),'expired unsuperseded card cannot be approved');
select set_config('test.op3',pg_temp.effect('$proposal3',150)->>'operationId',true);
select ok(atum.google_mcp_owner_decide(current_setting('ch.owner')::uuid,current_setting('test.op3')::uuid,
 (select draft_digest from atum_private.google_mcp_effects where operation_id=current_setting('test.op3')::uuid),'approve',null),'explicit owner card approves without typed yes');
select ok(not atum.google_mcp_owner_decide(current_setting('ch.owner')::uuid,current_setting('test.op3')::uuid,
 (select draft_digest from atum_private.google_mcp_effects where operation_id=current_setting('test.op3')::uuid),'approve',null),'approval is single-use');
select is(pg_temp.effect('$confirm3',160,current_setting('test.op3')::uuid)->>'dispatch','true','fresh third effect dispatched');
select ok(atum.google_mcp_effect_finish(current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,current_setting('test.op3')::uuid,'{"messageId":"provider-receipt"}'),'provider receipt persisted');
select is(pg_temp.effect('$confirm3',160,current_setting('test.op3')::uuid)->'result','{"messageId":"provider-receipt"}'::jsonb,'completed operation reconciles without redispatch');
select ok(not has_table_privilege('service_role','atum_private.google_mcp_effects','INSERT'),'service cannot forge journal columns directly');
select ok(not has_function_privilege('authenticated','atum.google_mcp_effect_finish(uuid,uuid,uuid,jsonb)','EXECUTE'),'client cannot mint success');
select set_config('test.old',pg_temp.effect('$old',170)->>'operationId',true);
select set_config('test.new',pg_temp.effect('$new',180)->>'operationId',true);
select throws_ok($$select pg_temp.effect('$yes',190,current_setting('test.old')::uuid)$$,'P0001','owner_turn_required','new proposal supersedes older');
select ok((select draft is null from atum_private.google_mcp_effects where operation_id=current_setting('test.old')::uuid),'superseded draft erased');
select ok(not atum.google_mcp_owner_decide(current_setting('ch.owner')::uuid,current_setting('test.old')::uuid,
 (select draft_digest from atum_private.google_mcp_effects where operation_id=current_setting('test.old')::uuid),'approve',null),'superseded card returns conflict');
select ok(not atum.google_mcp_owner_decide(current_setting('ch.owner')::uuid,current_setting('test.op2')::uuid,
 (select draft_digest from atum_private.google_mcp_effects where operation_id=current_setting('test.op2')::uuid),'approve',null),'expired card returns conflict');
select set_config('test.decline',pg_temp.effect('$decline',210)->>'operationId',true);
select ok(atum.google_mcp_owner_decide(current_setting('ch.owner')::uuid,current_setting('test.decline')::uuid,
 (select draft_digest from atum_private.google_mcp_effects where operation_id=current_setting('test.decline')::uuid),'decline',null),'owner can decline');
select ok((select state='failed' and draft is null and decision='declined' and decided_by=current_setting('ch.owner')::uuid
 from atum_private.google_mcp_effects where operation_id=current_setting('test.decline')::uuid),'decline durable and draft erased');
select throws_ok($$select pg_temp.effect('$declined-confirm',220,current_setting('test.decline')::uuid)$$,'P0001','owner_turn_required','declined proposal cannot dispatch');
select ok(not has_function_privilege('authenticated','atum.google_mcp_owner_decide(uuid,uuid,text,text,bigint)','EXECUTE'),'client cannot directly approve SQL');
select set_config('test.new',pg_temp.effect('$new-generation-check',230)->>'operationId',true);
update atum_private.agent_runtime set generation=2 where agent=current_setting('ch.agent')::uuid;
select throws_ok($$select pg_temp.effect('$yes2',200,current_setting('test.new')::uuid)$$,'P0001','owner_turn_required','runtime generation mismatch refuses');
select ok((select draft is null from atum_private.google_mcp_effects where operation_id=current_setting('test.op3')::uuid),'terminal draft erased');
select * from finish();
rollback;
