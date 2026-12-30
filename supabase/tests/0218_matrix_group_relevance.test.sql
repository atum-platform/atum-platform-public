begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
insert into atum.principals(id,kind) values
 ('00000000-0218-4000-8000-000000000001','human'),
 ('00000000-0218-4000-8000-000000000002','agent'),
 ('00000000-0218-4000-8000-000000000003','agent'),
 ('00000000-0218-4000-8000-000000000004','human'),
 ('00000000-0218-4000-8000-000000000005','agent');
insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user) values
 ('00000000-0218-4000-8000-000000000001','00000000-0218-4000-8000-000000000002','test-0218','bot-a','@a:test'),
 ('00000000-0218-4000-8000-000000000001','00000000-0218-4000-8000-000000000003','test-0218','bot-b','@b:test'),
 ('00000000-0218-4000-8000-000000000004','00000000-0218-4000-8000-000000000005','test-0218','bot-c','@c:test');
select ledger.topup('00000000-0218-4000-8000-000000000001',1000000,'systemone-0218','topup:systemone-0218');
create temporary table claim as select atum.matrix_group_route_claim(
 '00000000-0218-4000-8000-000000000001','!room:test','$event','["@a:test","@b:test"]',repeat('a',64)) value;
select is((select value->>'state' from claim),'claimed','first request owns inference');
select is(atum.matrix_group_route_claim('00000000-0218-4000-8000-000000000001','!room:test','$event',
 '["@a:test","@b:test"]',repeat('b',64))->>'state','pending','different snapshot shares pending decision');
select is(atum.matrix_group_route_claim('00000000-0218-4000-8000-000000000001','!room:test','$event',
 '["@a:test"]',repeat('a',64))->>'state','conflict','changed candidate roster cannot reuse indexes');
select throws_ok($q$select atum.matrix_group_route_claim('00000000-0218-4000-8000-000000000001','!room:test','$foreign',
 '["@c:test"]',repeat('a',64))$q$,'42501','matrix_group_routing_denied','foreign bot rejected');
select throws_ok($q$select atum.matrix_group_route_claim('00000000-0218-4000-8000-000000000001','!room:test','$unsorted',
 '["@b:test","@a:test"]',repeat('a',64))$q$,'P0001','matrix_invalid','noncanonical roster rejected');
create temporary table route_hold as select (ledger.hold(
 '00000000-0218-4000-8000-000000000001',1000,'usage','systemone-0218:hold')->>'hold')::uuid id;
select throws_ok($q$select atum.matrix_group_route_resolve('00000000-0218-4000-8000-000000000001','!room:test','$event',
 '00000000-0218-4000-8000-000000000009',null,null,0,false,'systemone:wrong')$q$,
 '42501','matrix_group_routing_denied','wrong token cannot resolve');
select throws_ok($q$select atum.matrix_group_route_resolve('00000000-0218-4000-8000-000000000001','!room:test','$event',
 (select (value->>'token')::uuid from claim),'{"answers":{"agent_0":{"type":"noul","noul":2},"agent_1":{"type":"noul","noul":0}}}',
 (select id from route_hold),500,true,'systemone:valid')$q$,
 'P0001','matrix_invalid','out of range scores refused');
select is((select state from ledger.holds where id=(select id from route_hold)),'open',
 'invalid response cannot settle the hold');
select is(atum.matrix_group_route_resolve('00000000-0218-4000-8000-000000000001','!room:test','$event',
 (select (value->>'token')::uuid from claim),'{"answers":{"agent_0":{"type":"noul","noul":0.9},"agent_1":{"type":"noul","noul":0}}}',
 (select id from route_hold),500,true,'systemone:valid')->>'state',
 'completed','valid narrow scores saved');
select is((select state||':'||charged::text from ledger.holds where id=(select id from route_hold)),'settled:500',
 'billing and the replayable decision commit together');
select is(atum.matrix_group_route_resolve('00000000-0218-4000-8000-000000000001','!room:test','$event',
 (select (value->>'token')::uuid from claim),'{"answers":{"agent_0":{"type":"noul","noul":0.9},"agent_1":{"type":"noul","noul":0}}}',
 (select id from route_hold),500,true,'systemone:valid')->>'state',
 'completed','a lost acknowledgement can replay the same atomic resolution');
select is((select state||':'||charged::text from ledger.holds where id=(select id from route_hold)),'settled:500',
 'replaying a completed resolution never charges twice');
select is(atum.matrix_group_route_claim('00000000-0218-4000-8000-000000000001','!room:test','$event',
 '["@a:test","@b:test"]',repeat('c',64))#>>'{response,answers,agent_0,noul}','0.9','completed result replays across snapshots');
select is((select request_sha256 from atum.matrix_group_routes where event='$event'),repeat('a',64),'first digest retained');
create temporary table late_claim as select atum.matrix_group_route_claim(
 '00000000-0218-4000-8000-000000000001','!room:test','$late-resolve','["@a:test"]',repeat('a',64)) value;
create temporary table late_hold as select (ledger.hold(
 '00000000-0218-4000-8000-000000000001',1000,'usage','systemone-0218:late')->>'hold')::uuid id;
update atum.matrix_group_routes set deadline_at=clock_timestamp()-interval '1 second' where event='$late-resolve';
select throws_ok($q$select atum.matrix_group_route_resolve('00000000-0218-4000-8000-000000000001','!room:test','$late-resolve',
 (select (value->>'token')::uuid from late_claim),'{"answers":{"agent_0":{"type":"noul","noul":0.9}}}',
 (select id from late_hold),500,true,'systemone:late')$q$,
 'P0001','matrix_group_routing_expired','an expired claimant cannot publish a late provider decision');
select is((select state from ledger.holds where id=(select id from late_hold)),'open',
 'rejecting a late decision leaves its ambiguous usage hold for stale settlement');
select atum.matrix_group_route_claim('00000000-0218-4000-8000-000000000001','!room:test','$stale','["@a:test"]',repeat('a',64));
update atum.matrix_group_routes set deadline_at=clock_timestamp()-interval '1 second' where event='$stale';
select is(atum.matrix_group_route_claim('00000000-0218-4000-8000-000000000001','!room:test','$stale',
 '["@a:test"]',repeat('b',64))->>'state','failed','expired pending claim never repeats inference');
select is(atum.matrix_group_route_claim('00000000-0218-4000-8000-000000000001','!room:test','$stale',
 '["@a:test"]',repeat('c',64))->>'state','failed','failure remains terminal');
create temporary table failed_claim as select atum.matrix_group_route_claim(
 '00000000-0218-4000-8000-000000000001','!room:test','$failed','["@a:test"]',repeat('a',64)) value;
select is(atum.matrix_group_route_resolve('00000000-0218-4000-8000-000000000001','!room:test','$failed',
 (select (value->>'token')::uuid from failed_claim),'null'::jsonb,null,0,false,'systemone:failed')->>'state',
 'failed','adapter JSON null marks failure without a hold');
select is(atum.matrix_group_route_resolve('00000000-0218-4000-8000-000000000001','!room:test','$failed',
 (select (value->>'token')::uuid from failed_claim),'null'::jsonb,null,0,false,'systemone:failed')->>'state',
 'failed','failed resolution replays idempotently');
select ok(not has_table_privilege('ledger_service','atum.matrix_group_routes','SELECT'),'gateway cannot read table directly');
select ok(not has_function_privilege('authenticated','atum.matrix_group_route_claim(uuid,text,text,jsonb,text)','EXECUTE'),
 'browser cannot claim decisions');
select ok(not has_function_privilege('authenticated',
 'atum.matrix_group_route_resolve(uuid,text,text,uuid,jsonb,uuid,bigint,boolean,text)','EXECUTE'),
 'browser cannot settle or reveal a decision');
select * from finish();
rollback;
