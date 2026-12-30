begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(39);
\ir ../../scripts/cloud-file-test-fixture.sql

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text; v_detail text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text,v_detail=pg_exception_detail;
  return v_state||':'||v_msg||coalesce(':'||nullif(v_detail,''),'');
end $$;
create function pg_temp.occ(p_input jsonb,p_digest text default repeat('c',64)) returns jsonb language sql as $$
  select atum.cloud_controller_occurrence('16100000-0000-4000-8000-000000000001',p_digest,current_setting('f.executor')::uuid,
    jsonb_build_object('executorId',current_setting('f.executor'),'protocol',3)||p_input) $$;
create function pg_temp.claim(p_schedule text,p_at bigint,p_window int default 1800000,p_token text default null,p_digest text default repeat('9',64)) returns jsonb language sql as $$
  select pg_temp.occ(jsonb_build_object('operation','claim','leaseToken',coalesce(p_token,(select r->>'leaseToken' from fl)),'scheduleId',p_schedule,
    'occurrenceAt',p_at,'definitionDigest',p_digest,'catchupWindowMs',p_window,'roomId','!cron:test')) $$;
create function pg_temp.now_ms() returns bigint language sql as $$ select floor(extract(epoch from clock_timestamp())*1000)::bigint $$;

select ok(has_function_privilege('service_role','atum.cloud_controller_occurrence(uuid,text,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('anon','atum.cloud_controller_occurrence(uuid,text,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('service_role','atum_private.cloud_occurrence_complete(uuid,uuid,text,integer)','EXECUTE')
  and not has_table_privilege('service_role','atum_private.cloud_occurrences','SELECT'),'occurrences are a controller capability only');

-- ── Claim ───────────────────────────────────────────────────────────────────────────
select is(pg_temp.err($$select pg_temp.occ('{"operation":"claim"}')$$),'P0001:matrix_invalid:invalid','a claim names every field');
select is(pg_temp.err(format('select pg_temp.claim(%L,%s,7200001)','morning-brief',pg_temp.now_ms())),'P0001:matrix_invalid:invalid',
  'the catch-up window is at most two hours');
select is(pg_temp.err(format('select pg_temp.occ(%L)',jsonb_build_object('operation','claim','leaseToken',(select r->>'leaseToken' from fl),'scheduleId','x',
  'occurrenceAt',pg_temp.now_ms(),'definitionDigest',repeat('9',64),'catchupWindowMs',120000,'roomId','!cron:test','agentPrincipal',current_setting('f.agent')))),
  'P0001:matrix_invalid:invalid','the controller cannot name the agent');
select is(pg_temp.err(format('select pg_temp.claim(%L,%s,1800000,%L)','morning-brief',pg_temp.now_ms(),gen_random_uuid())),'P0001:matrix_denied:stale_term',
  'only the current lease term claims');
select is(pg_temp.err(format('select pg_temp.claim(%L,%s)','morning-brief',pg_temp.now_ms()+3600000)),'P0001:matrix_denied:wrong_state',
  'an occurrence is claimed when it is due, not before');
select is(pg_temp.err($$select atum.cloud_controller_occurrence('16100000-0000-4000-8000-000000000001',repeat('f',64),current_setting('f.executor')::uuid,
  jsonb_build_object('operation','published','executorId',current_setting('f.executor'),'protocol',3,'occurrenceId',gen_random_uuid(),'publishedEvent','$x'))$$),
  'P0001:matrix_denied','a stale controller credential is refused');
select set_config('t.at',(pg_temp.now_ms()-1000)::text,true);
create temporary table c1 on commit drop as select pg_temp.claim('morning-brief',current_setting('t.at')::bigint) r;
select is((select r->>'state' from c1),'claimed','the first claim wins');
select ok((select (r->>'expiresAt')::bigint between pg_temp.now_ms()+100000 and pg_temp.now_ms()+121000 from c1),'a claim lasts 120 s');
select ok((select r ?& array['occurrenceId','state','scheduleId','occurrenceAt','agentPrincipal','executorId','roomId','expiresAt']
  and r->>'agentPrincipal'=current_setting('f.agent') and (r->>'occurrenceAt')::bigint=current_setting('t.at')::bigint from c1),'the response is the occurrence.response shape');
select is(pg_temp.claim('morning-brief',current_setting('t.at')::bigint)->>'occurrenceId',(select r->>'occurrenceId' from c1),'a repeated claim is the same occurrence');
select is(pg_temp.err(format('select pg_temp.claim(%L,%s,1800000,null,%L)','morning-brief',current_setting('t.at'),repeat('8',64))),
  'PT409:matrix_conflict:request_conflict','the first claim fixes the definition digest');
create temporary table missed on commit drop as select pg_temp.claim('nightly',pg_temp.now_ms()-7200000,120000) r;
select is((select r->>'state'||':'||(r->>'skipReason') from missed),'skipped:missed','a claim after its catch-up window is recorded missed');
select is((select (r->>'expiresAt')::bigint-(r->>'occurrenceAt')::bigint from missed),120000::bigint,'a missed occurrence expired at the end of its window');
select is(pg_temp.claim('nightly',(select (r->>'occurrenceAt')::bigint from missed),120000)->>'state','skipped','a missed run is never replayed');

-- ── Dispatch ────────────────────────────────────────────────────────────────────────
create temporary table busy_claim on commit drop as select pg_temp.claim('busy',pg_temp.now_ms()-500) r;
-- 0215: the agent's own running turn is in the way, not money: the dispatch waits (busy, rolled
-- back) instead of committing a skip. A real funding denial is still a committed `unfunded` skip
-- stored under the occurrence's key (0215_cloud_admission_busy.test.sql, with the retry).
select is(pg_temp.err(format('select pg_temp.occ(%L)',jsonb_build_object('operation','dispatch','leaseToken',(select r->>'leaseToken' from fl),
  'occurrenceId',(select r->>'occurrenceId' from busy_claim)))),'P0001:matrix_denied:busy',
  'an occurrence due while its agent''s turn holds the agent''s one task slot waits as busy, not a skip');
select is((select o.state||':'||(select count(*) from atum.cloud_admission_denials where idempotency_key='occurrence:'||o.id::text)
  from atum_private.cloud_occurrences o where o.id=(select (r->>'occurrenceId')::uuid from busy_claim)),'claimed:0',
  'it stays claimed, to dispatch again, and that busy admission is not stored');
-- Finish the fixture's running turn, which held the agent's one task slot.
select atum.cloud_controller_invocation('16100000-0000-4000-8000-000000000001',jsonb_build_object('operation','complete','executorId',current_setting('f.executor'),
  'protocol',3,'admission','automatic','leaseToken',(select r->>'leaseToken' from fl),'roomId','!files:test','eventId','$files','requestHash',repeat('a',64),
  'senderDevice','OWNER','invocationId',current_setting('f.invocation'),'outcome','answered','usage',jsonb_build_object('computeSeconds',1)));
create temporary table d1 on commit drop as select pg_temp.occ(jsonb_build_object('operation','dispatch','leaseToken',(select r->>'leaseToken' from fl),
  'occurrenceId',(select r->>'occurrenceId' from c1))) r;
select is((select r->>'state' from d1),'dispatched','a funded claim dispatches');
select ok((select r->'grants'->'model' ?& array['token','expiresAt','aliases','ceilingMicroProtons','funding'] and r->'budget'->>'funding'='wallet' from d1),
  'dispatch returns the same model grant and budget a turn gets');
select is((select idempotency_key from atum.cloud_admission_reservations where id=(select (r->'budget'->>'reservationId')::uuid from d1)),
  'occurrence:'||(select r->>'occurrenceId' from c1),'the reservation is keyed occurrence:<id>');
select is((select state||':'||event||':'||(lease_token::text=(select r->>'leaseToken' from fl))::text from atum.matrix_invocations where fence=(select (r->>'occurrenceId')::uuid from d1)),
  'dispatched:$atum-occurrence-'||(select r->>'occurrenceId' from c1)||':true','the occurrence is one dispatched ledger row under the lease term');
select is(atum.cloud_model_grant_check(encode(extensions.digest((select r->'grants'->'model'->>'token' from d1),'sha256'),'hex'),
  '16100000-0000-4000-8000-000000000001',repeat('c',64))->>'state','active','the gateway''s unchanged grant check accepts the occurrence grant');
select is(pg_temp.err(format('select pg_temp.occ(%L)',jsonb_build_object('operation','dispatch','leaseToken',(select r->>'leaseToken' from fl),
  'occurrenceId',(select r->>'occurrenceId' from c1)))),'P0001:matrix_denied:already_dispatched','a dispatched occurrence never dispatches again');
select is(pg_temp.err(format('select pg_temp.occ(%L)',jsonb_build_object('operation','dispatch','leaseToken',(select r->>'leaseToken' from fl),
  'occurrenceId',gen_random_uuid()))),'P0001:matrix_not_found','an unknown occurrence is not found');

-- ── Complete and publish ────────────────────────────────────────────────────────────
create temporary table done1 on commit drop as select pg_temp.occ(jsonb_build_object('operation','complete','occurrenceId',(select r->>'occurrenceId' from c1),
  'outcome','answered','usage',jsonb_build_object('computeSeconds',7))) r;
select ok((select r->>'state'='completed' and r->>'outcome'='answered' and r ? 'transactionId' from done1),'completion records the outcome and a transaction');
select is((select state from atum.cloud_admission_reservations where id=(select (r->'budget'->>'reservationId')::uuid from d1)),'settled','completion settles the funding');
select is((select outcome||':'||compute_seconds from atum_private.cloud_invocation_outcomes where invocation=(select (r->>'occurrenceId')::uuid from c1)),'answered:7',
  'the outcome is the same ledger fact a turn records');
select is((select transaction_id::text from atum.matrix_invocations where fence=(select (r->>'occurrenceId')::uuid from c1)),(select r->>'transactionId' from done1),
  'the ledger row carries the same transaction');
select is(pg_temp.occ(jsonb_build_object('operation','complete','occurrenceId',(select r->>'occurrenceId' from c1),'outcome','failed','usage',jsonb_build_object('computeSeconds',1)))->>'transactionId',
  (select r->>'transactionId' from done1),'a repeated completion returns the recorded transaction');
select is(pg_temp.occ(jsonb_build_object('operation','published','occurrenceId',(select r->>'occurrenceId' from c1),'publishedEvent','$cron-reply'))->>'publishedEvent',
  '$cron-reply','publication is recorded once');
select is(pg_temp.err(format('select pg_temp.occ(%L)',jsonb_build_object('operation','published','occurrenceId',(select r->>'occurrenceId' from c1),'publishedEvent','$other'))),
  'P0001:matrix_denied:wrong_state','a different publication of the same occurrence is refused');

-- ── Lease change, reclaim, stop, capacity and revocation ──────────────────────────────
create temporary table c2 on commit drop as select pg_temp.claim('afternoon',pg_temp.now_ms()-200) r;
select atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',jsonb_build_object('operation','release','executorId',current_setting('f.executor'),
  'protocol',3,'leaseToken',(select r->>'leaseToken' from fl)));
create temporary table fl2 on commit drop as select atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',jsonb_build_object('operation','acquire',
  'executorId',current_setting('f.executor'),'protocol',3,'readiness',jsonb_build_object('runtimeRevision','64d4840438',
  'capabilities','["browser","files","models","shell"]'::jsonb,'definitionRevision',7))) r;
select is(pg_temp.err(format('select pg_temp.occ(%L)',jsonb_build_object('operation','dispatch','leaseToken',(select r->>'leaseToken' from fl),
  'occurrenceId',(select r->>'occurrenceId' from c2)))),'P0001:matrix_denied:stale_term','an old term cannot dispatch after the lease moved');
select is(pg_temp.err(format('select pg_temp.claim(%L,%s,1800000,%L)','afternoon',(select r->>'occurrenceAt' from c2),(select r->>'leaseToken' from fl2))),
  'P0001:matrix_denied:wrong_state','a new term waits for the old claim to expire');
update atum_private.cloud_occurrences set expires_at=clock_timestamp()-interval '1 second' where id=(select (r->>'occurrenceId')::uuid from c2);
select is(pg_temp.claim('afternoon',(select (r->>'occurrenceAt')::bigint from c2),1800000,(select r->>'leaseToken' from fl2))->>'state','claimed',
  'an expired claim is reclaimed by the new term inside the window');
insert into atum_private.cloud_turn_stops(owner,agent,room,event) values(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'!cron:test',
  '$atum-occurrence-'||(select r->>'occurrenceId' from c2));
select is(pg_temp.occ(jsonb_build_object('operation','dispatch','leaseToken',(select r->>'leaseToken' from fl2),'occurrenceId',(select r->>'occurrenceId' from c2)))->>'skipReason',
  'stopped','an owner stop before dispatch records the occurrence stopped');
create temporary table c3 on commit drop as select pg_temp.claim('evening',pg_temp.now_ms()-100,1800000,(select r->>'leaseToken' from fl2)) r;
update atum_private.cloud_dispatch_policy set active=false;
select is(pg_temp.occ(jsonb_build_object('operation','dispatch','leaseToken',(select r->>'leaseToken' from fl2),'occurrenceId',(select r->>'occurrenceId' from c3)))->>'skipReason',
  'capacity_unavailable','no dispatch policy records capacity_unavailable');
update atum_private.cloud_dispatch_policy set active=true;
create temporary table c4 on commit drop as select pg_temp.claim('late',pg_temp.now_ms()-100,1800000,(select r->>'leaseToken' from fl2)) r;
select atum.cloud_enrollment_revoke(current_setting('f.owner')::uuid,(select id from atum_private.cloud_enrollments where executor=current_setting('f.executor')::uuid));
select is(pg_temp.occ(jsonb_build_object('operation','dispatch','leaseToken',(select r->>'leaseToken' from fl2),'occurrenceId',(select r->>'occurrenceId' from c4)))->>'skipReason',
  'revoked','a revoked enrollment records its claimed occurrence revoked');
select is(pg_temp.err(format('select pg_temp.claim(%L,%s,1800000,%L)','later',pg_temp.now_ms(),(select r->>'leaseToken' from fl2))),
  'P0001:matrix_denied:not_eligible','a revoked enrollment claims nothing');
select is((select count(*) from atum_private.cloud_occurrences where state='skipped'),4::bigint,'each of the four refusals left exactly one durable skipped occurrence');
select * from finish();
rollback;
