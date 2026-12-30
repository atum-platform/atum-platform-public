\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
-- 0526: the Work settlement reports (contract spec/work-route/v1.1). The Mac's content-free, request-correlated stop
-- reports reach the platform idempotently, and the agent reads the settled outcome of its own requests.

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text; v_detail text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text,v_detail=pg_exception_detail;
  return v_state||':'||v_msg||coalesce(':'||nullif(v_detail,''),'');
end $$;

-- ── Fixtures: an owner with two assistants, a second owner, one Mac with a prepared route ───────────────────────────
select set_config('w.owner',atum.matrix_resolve_principal('https://work.test','O-WSET-1')->>'principal',true);
select set_config('w.other',atum.matrix_resolve_principal('https://work.test','O-WSET-2')->>'principal',true);
select set_config('w.a1',atum.matrix_assign_agent(current_setting('w.owner')::uuid,'https://work.test','wset-a1','@wset-a1:work.test')::text,true);
select set_config('w.a2',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values (current_setting('w.a2')::uuid,'agent');
insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user)
  values (current_setting('w.owner')::uuid,current_setting('w.a2')::uuid,'https://work.test','wset-a2','@wset-a2:work.test');
insert into atum.assistants(owner_principal,principal,identity_id,display_name,is_default)
  values (current_setting('w.owner')::uuid,current_setting('w.a2')::uuid,gen_random_uuid(),'Settlement fixture two',false);
select set_config('w.b1',atum.matrix_assign_agent(current_setting('w.other')::uuid,'https://work.test','wset-b1','@wset-b1:work.test')::text,true);
select set_config('w.dev','c6b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d',true);
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,
  matrix_user_id,matrix_device_id,matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state)
select current_setting('w.dev')::uuid,current_setting('w.owner')::uuid,'MacBook Pro','26.6.2',k,atum_private.key_id(k),k,atum_private.key_id(k),'@w:work.test','WSETMAC',
  'aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,array['terminal'],array['fixture'],'active'
from (select atum_private.p256_spki('MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEn7MS_Ta1NcBesRiLAERvMa8mF_C4HIXDTWMQNKoAG53QotMH0l6fM9PMoM3sLL9Fss8ZWenswDiW5Fod98NpNg') k) f;

create function pg_temp.enroll(p_epoch int default 1) returns jsonb language sql as $$
  select atum.device_service_work_enroll(current_setting('w.owner')::uuid,jsonb_build_object('operation','work_enroll','deviceServiceId',current_setting('w.dev'),
    'socketPath','/Users/nm/.atum/w/0123456789ab/g','gateId',jsonb_build_object('deviceServiceId',current_setting('w.dev'),'accountId',current_setting('w.owner'),'routeEpoch',p_epoch))) $$;
create function pg_temp.pull(p_applied bigint,p_epoch int default 1) returns jsonb language sql as $$
  select atum.device_service_work_sync_pull(current_setting('w.owner')::uuid,jsonb_build_object('operation','work_sync_pull','deviceServiceId',current_setting('w.dev'),
    'accountId',current_setting('w.owner'),'appliedSeq',p_applied,'routeEpoch',p_epoch)) $$;
create function pg_temp.event(p_kind text,p_epoch int) returns jsonb language sql as $$
  select atum.device_service_work_mac_event(current_setting('w.owner')::uuid,jsonb_build_object('operation','work_mac_event','deviceServiceId',current_setting('w.dev'),
    'accountId',current_setting('w.owner'),'kind',p_kind,'routeEpoch',p_epoch,'at',1790000000000)) $$;
create function pg_temp.now_ms() returns bigint language sql as $$ select floor(extract(epoch from clock_timestamp())*1000)::bigint $$;
-- Settlement times are relative to the run: retention is judged against the clock, so a fixed date would rot.
select set_config('w.settled',(pg_temp.now_ms()-60000)::text,true);
-- A request id is 22 to 64 characters of the URL-safe alphabet; the tests make them from a number.
create function pg_temp.rid(p int) returns text language sql as $$ select 'wsetreq'||lpad(p::text,15,'0') $$;
create function pg_temp.rep(p_agent text,p_n int,p_over jsonb default '{}') returns jsonb language sql as $$
  select jsonb_build_object('agentPrincipal',p_agent,'requestId',pg_temp.rid(p_n),'routeEpochAtAdmit',1,'agentGenerationAtAdmit',2,
    'scope','agent','outcome','stopped','revocationId',7,'settledAt',current_setting('w.settled')::bigint)||p_over $$;
create function pg_temp.msg(p_reports jsonb,p_epoch int default 1,p_over jsonb default '{}') returns jsonb language sql as $$
  select jsonb_build_object('operation','work_mac_settlements','deviceServiceId',current_setting('w.dev'),'accountId',current_setting('w.owner'),
    'routeEpoch',p_epoch,'reports',p_reports)||p_over $$;
create function pg_temp.settle(p_input jsonb,p_owner uuid default current_setting('w.owner')::uuid) returns jsonb language sql as $$
  select atum.device_service_work_mac_settlements(p_owner,p_input) $$;
create function pg_temp.read(p_cred text default current_setting('w.cred',true)) returns jsonb language sql as $$
  select atum.agent_runtime_work_settlements(p_cred) $$;
create function pg_temp.ids(p_read jsonb) returns jsonb language sql as $$
  select coalesce(jsonb_agg(s->>'requestId' order by s->>'requestId'),'[]'::jsonb) from jsonb_array_elements(p_read->'settlements') s $$;

-- ── Privileges and content-freedom ──────────────────────────────────────────────────────────────────────────────────
select ok(not has_table_privilege('service_role','atum_private.work_settlements','SELECT') and not has_table_privilege('authenticated','atum_private.work_settlements','SELECT')
  and not has_table_privilege('anon','atum_private.work_settlements','SELECT'),'the settlement table is private; only the RPCs reach it');
select ok(has_function_privilege('service_role','atum.device_service_work_mac_settlements(uuid,jsonb)','EXECUTE')
  and has_function_privilege('service_role','atum.agent_runtime_work_settlements(text)','EXECUTE')
  and not has_function_privilege('anon','atum.device_service_work_mac_settlements(uuid,jsonb)','EXECUTE')
  and not has_function_privilege('authenticated','atum.agent_runtime_work_settlements(text)','EXECUTE'),'only the service composition calls the settlement RPCs');
select is((select string_agg(column_name::text,',' order by column_name::text collate "C") from information_schema.columns where table_schema='atum_private' and table_name='work_settlements'),
  'agent_generation_at_admit,agent_principal,device_service_id,outcome,received_at,request_id,revocation_id,route_epoch_at_admit,scope,settled_ms',
  'the table holds exactly the content-free report: no thread, text, owner event, call or secret column');

-- ── Before the Mac enrolled for Work, and the validation of the message ─────────────────────────────────────────────
select is(pg_temp.err(format('select pg_temp.settle(%L)',pg_temp.msg(jsonb_build_array(pg_temp.rep(current_setting('w.a1'),1))))),'P0001:matrix_not_found:not_enrolled','a Mac with no Work enrollment reports nothing');
select pg_temp.enroll();
update atum_private.work_routes set grant_accepted_ms=1790000000000,grant_epoch=1;
select pg_temp.pull(0); -- announces both assistants to this Mac (a state row each)
select is(pg_temp.err(format('select pg_temp.settle(%L)',pg_temp.msg('[]'::jsonb))),'P0001:matrix_invalid:invalid','an empty batch is invalid');
select is(pg_temp.err(format('select pg_temp.settle(%L)',pg_temp.msg((select jsonb_agg(pg_temp.rep(current_setting('w.a1'),g)) from generate_series(1,65) g)))),'P0001:matrix_invalid:invalid','65 reports are invalid (at most 64)');
select is(pg_temp.err(format('select pg_temp.settle(%L)',pg_temp.msg('{}'::jsonb))),'P0001:matrix_invalid:invalid','reports must be an array');
select is(pg_temp.err(format('select pg_temp.settle(%L)',pg_temp.msg(jsonb_build_array(pg_temp.rep(current_setting('w.a1'),1)),1,'{"extra":1}'))),'P0001:matrix_invalid:invalid','an unknown message field is refused');
select is(pg_temp.err(format('select pg_temp.settle(%L)',pg_temp.msg(jsonb_build_array(pg_temp.rep(current_setting('w.a1'),1,'{"threadId":"mcp:launch:x"}'))))),'P0001:matrix_invalid:invalid','a report naming a thread is refused (content-free)');
select is(pg_temp.err(format('select pg_temp.settle(%L)',pg_temp.msg(jsonb_build_array(pg_temp.rep(current_setting('w.a1'),1,'{"task":"x"}'))))),'P0001:matrix_invalid:invalid','a report carrying task text is refused');
select is(pg_temp.err(format('select pg_temp.settle(%L)',pg_temp.msg(jsonb_build_array(pg_temp.rep(current_setting('w.a1'),1,'{"outcome":"completed"}'))))),'P0001:matrix_invalid:invalid','an unknown outcome is invalid');
select is(pg_temp.err(format('select pg_temp.settle(%L)',pg_temp.msg(jsonb_build_array(pg_temp.rep(current_setting('w.a1'),1,'{"scope":"mac"}'))))),'P0001:matrix_invalid:invalid','an unknown scope is invalid');
select is(pg_temp.err(format('select pg_temp.settle(%L)',pg_temp.msg(jsonb_build_array(pg_temp.rep(current_setting('w.a1'),1,'{"requestId":"short"}'))))),'P0001:matrix_invalid:invalid','a malformed request id is invalid');
select is(pg_temp.err(format('select pg_temp.settle(%L)',pg_temp.msg(jsonb_build_array(pg_temp.rep(current_setting('w.a1'),1,'{"routeEpochAtAdmit":0}'))))),'P0001:matrix_invalid:invalid','an admit epoch of 0 is invalid');
select is(pg_temp.err(format('select pg_temp.settle(%L)',pg_temp.msg(jsonb_build_array(pg_temp.rep(current_setting('w.a1'),1,'{"routeEpochAtAdmit":"abc"}'))))),'P0001:matrix_invalid:invalid','a non-numeric epoch is invalid, not a cast error');
select is(pg_temp.err(format('select pg_temp.settle(%L)',pg_temp.msg(jsonb_build_array(pg_temp.rep(current_setting('w.a1'),1,'{"routeEpochAtAdmit":2}'))))),'P0001:matrix_invalid:invalid','a request cannot have been admitted above the Mac''s current epoch');
select is(pg_temp.err(format('select pg_temp.settle(%L)',pg_temp.msg(jsonb_build_array(pg_temp.rep(current_setting('w.a1'),1)),0))),'P0001:matrix_invalid:invalid','a route epoch of 0 is invalid');
select is(pg_temp.err(format('select pg_temp.settle(%L)',pg_temp.msg(jsonb_build_array(pg_temp.rep(current_setting('w.a1'),1)),1,jsonb_build_object('accountId',current_setting('w.other'))))),'P0001:matrix_invalid:invalid','a message naming another account is invalid');
select is(pg_temp.err(format('select pg_temp.settle(%L,%L)',pg_temp.msg(jsonb_build_array(pg_temp.rep(current_setting('w.a1'),1))),current_setting('w.other'))),'P0001:matrix_invalid:invalid','another owner cannot report for this Mac (the account does not match)');
select is(pg_temp.err(format('select pg_temp.settle(%L,%L)',pg_temp.msg(jsonb_build_array(pg_temp.rep(current_setting('w.a1'),1)),1,jsonb_build_object('accountId',current_setting('w.other'))),current_setting('w.other'))),'P0001:matrix_not_found','... and naming itself does not find a Mac that is not theirs');
select is(pg_temp.err(format('select pg_temp.settle(%L)',pg_temp.msg(jsonb_build_array(pg_temp.rep(current_setting('w.a1'),1)),1,jsonb_build_object('operation','work_sync_pull')))),'P0001:matrix_invalid:invalid','the operation must be work_mac_settlements');
select is((select count(*)::int from atum_private.work_settlements),0,'a refused message stores nothing');
select is(pg_temp.err(format('select pg_temp.settle(%L)',pg_temp.msg(jsonb_build_array(pg_temp.rep(current_setting('w.a1'),1),pg_temp.rep(current_setting('w.a1'),2,'{"outcome":"nope"}'))))),
  'P0001:matrix_invalid:invalid','one malformed report refuses the whole batch');
select is((select count(*)::int from atum_private.work_settlements),0,'... and none of it is stored');

-- ── Receiving: stored, idempotent, scoped ───────────────────────────────────────────────────────────────────────────
select is(pg_temp.settle(pg_temp.msg(jsonb_build_array(pg_temp.rep(current_setting('w.a1'),1)))),jsonb_build_object('deviceServiceId',current_setting('w.dev'),'accepted',1,'ignored',0),'one report is accepted');
select is((select outcome||':'||scope||':'||route_epoch_at_admit||':'||agent_generation_at_admit from atum_private.work_settlements),'stopped:agent:1:2','it is stored as sent');
select is(pg_temp.settle(pg_temp.msg(jsonb_build_array(pg_temp.rep(current_setting('w.a1'),1,'{"outcome":"never_sent","scope":"route"}'))))->>'accepted','1','a repeat is acknowledged (so the Mac clears it) ...');
select is((select outcome||':'||scope from atum_private.work_settlements),'stopped:agent','... and changes nothing: the first report stands');
select is((select count(*)::int from atum_private.work_settlements),1,'one row per (Mac, agent, request id)');
select is(pg_temp.settle(pg_temp.msg(jsonb_build_array(pg_temp.rep(current_setting('w.a1'),2),pg_temp.rep(current_setting('w.a2'),3,'{"scope":"route","outcome":"never_sent"}'),
  pg_temp.rep(gen_random_uuid()::text,4),pg_temp.rep(current_setting('w.b1'),5),pg_temp.rep(current_setting('w.a1'),2))))->'accepted',to_jsonb(3),
  'a batch: stored new, stored other agent, and a duplicate inside the batch all count as accepted');
select is((pg_temp.settle(pg_temp.msg(jsonb_build_array(pg_temp.rep(gen_random_uuid()::text,6),pg_temp.rep(current_setting('w.b1'),7))))->>'ignored')::int,2,
  'an agent never named to this Mac (a stranger, or another owner''s) is ignored: counted, not stored');
select is((select count(*)::int from atum_private.work_settlements),3,'only the announced assistants'' reports are stored (requests 1, 2 and 3)');
select is((select count(*)::int from atum_private.work_settlements where agent_principal in (current_setting('w.b1')::uuid)),0,'nothing is stored for another owner''s assistant');

-- the route epoch: forward only, like every Work operation
select pg_temp.event('route_closed',3);
select is(pg_temp.err(format('select pg_temp.settle(%L)',pg_temp.msg(jsonb_build_array(pg_temp.rep(current_setting('w.a1'),8)),2))),'PT409:matrix_conflict:stale_epoch','a Mac whose epoch is behind the record is refused stale_epoch');
select is(pg_temp.settle(pg_temp.msg(jsonb_build_array(pg_temp.rep(current_setting('w.a1'),8,'{"routeEpochAtAdmit":2,"scope":"route"}')),3))->>'accepted','1','at the current epoch, an older admit epoch is accepted (the Mac moved on after admit)');
select is((select route_epoch from atum_private.work_routes),3,'a newer epoch advances the record, like every Work operation');

-- ── The agent's read of its own requests ────────────────────────────────────────────────────────────────────────────
insert into atum_private.cloud_controllers(id,capacity) values ('45800000-0000-4000-8000-000000000010',10);
insert into atum.matrix_executors(id,owner,agent,device,operation_id,state)
  values ('45800000-0000-4000-8000-000000000011',current_setting('w.owner')::uuid,current_setting('w.a1')::uuid,'WSETX',gen_random_uuid(),'active');
insert into atum_private.cloud_enrollments(owner,agent,kind,executor,controller,request_id,request_hash,disclosure_version,state,trust)
  values (current_setting('w.owner')::uuid,current_setting('w.a1')::uuid,'cloud','45800000-0000-4000-8000-000000000011','45800000-0000-4000-8000-000000000010',gen_random_uuid(),repeat('d',64),1,'active','trusted');
insert into atum_private.agent_runtime(agent,owner,runtime,generation,computer,incarnation,image,home_root,credential_binding)
  values (current_setting('w.a1')::uuid,current_setting('w.owner')::uuid,'hermes',1,'45800000-0000-4000-8000-000000000001','45800000-0000-4000-8000-000000000002','hermes:test','/agents/w','opaque');
select atum.agent_runtime_host_register('45800000-0000-4000-8000-000000000001','45800000-0000-4000-8000-000000000002',repeat('a',64));
select set_config('w.cred',atum.agent_runtime_start('45800000-0000-4000-8000-000000000001','45800000-0000-4000-8000-000000000002',repeat('a',64),current_setting('w.a1')::uuid,'owner',1)->>'credential',true);
create temporary table got on commit drop as select pg_temp.read() r;
select is((select r->>'agent' from got),current_setting('w.a1'),'the read is for the credential''s own agent');
select is((select r->>'owner' from got),current_setting('w.owner'),'... on the credential''s own owner''s Macs');
select is(pg_temp.ids((select r from got)),jsonb_build_array(pg_temp.rid(1),pg_temp.rid(2),pg_temp.rid(8)),
  'it returns its own reports only: not the other assistant''s request 3, and nothing it was never told');
select is((select s from got,jsonb_array_elements(r->'settlements') s where s->>'requestId'=pg_temp.rid(1)),
  jsonb_build_object('deviceServiceId',current_setting('w.dev'),'requestId',pg_temp.rid(1),'scope','agent','outcome','stopped','routeEpochAtAdmit',1,'agentGenerationAtAdmit',2,'settledAt',current_setting('w.settled')::bigint),
  'each settlement is exactly work.agent.settlements'' shape: no revocation id, no thread');
select is((select array_agg(k order by k) from got,jsonb_array_elements(r->'settlements') s,jsonb_object_keys(s) k where s->>'requestId'=pg_temp.rid(1)),
  array['agentGenerationAtAdmit','deviceServiceId','outcome','requestId','routeEpochAtAdmit','scope','settledAt'],'the keys are exactly the contract''s');
select is((select array_agg(k order by k) from got,jsonb_object_keys(r) k),array['agent','owner','settlements'],'the answer carries nothing else');
select is(pg_temp.err(format('select pg_temp.read(%L)','not-a-credential')),'P0001:runtime_credential_denied','a wrong credential is refused');
select is(pg_temp.err('select pg_temp.read(null)'),'P0001:runtime_credential_denied','a missing credential is refused');
-- newest first, bounded at 64, none past the retention
update atum_private.work_settlements set settled_ms=current_setting('w.settled')::bigint+999 where request_id=pg_temp.rid(8);
select is((select s->>'requestId' from jsonb_array_elements(pg_temp.read()->'settlements') s limit 1),pg_temp.rid(8),'newest settledAt first');
insert into atum_private.work_settlements(device_service_id,agent_principal,request_id,route_epoch_at_admit,agent_generation_at_admit,scope,outcome,revocation_id,settled_ms)
  select current_setting('w.dev')::uuid,current_setting('w.a1')::uuid,pg_temp.rid(1000+g),1,1,'agent','stopped',1,current_setting('w.settled')::bigint+1000+g from generate_series(1,70) g;
select is(jsonb_array_length(pg_temp.read()->'settlements'),64,'at most 64 settlements, however many are stored');
select is((select s->>'requestId' from jsonb_array_elements(pg_temp.read()->'settlements') s limit 1),pg_temp.rid(1070),'... the newest of them');
delete from atum_private.work_settlements where request_id>=pg_temp.rid(1000);
update atum_private.work_settlements set received_at=clock_timestamp()-interval '31 days' where request_id=pg_temp.rid(1);
select is(pg_temp.ids(pg_temp.read()),jsonb_build_array(pg_temp.rid(2),pg_temp.rid(8)),'a report past the retention is not returned, even before a pruning report arrives');
update atum_private.work_settlements set received_at=clock_timestamp() where request_id=pg_temp.rid(1);


-- ── Retention is explicit: an expired report is ignored, never accepted-then-pruned (fix round) ──────────────────────
create function pg_temp.msg3(p_reports jsonb) returns jsonb language sql as $$ select pg_temp.msg(p_reports,3) $$;
create function pg_temp.total(j jsonb) returns int language sql as $$ select (j->>'accepted')::int+(j->>'ignored')::int $$;
select is(pg_temp.total(pg_temp.settle(pg_temp.msg3(jsonb_build_array(pg_temp.rep(current_setting('w.a1'),20),pg_temp.rep(current_setting('w.a1'),21),
  pg_temp.rep(gen_random_uuid()::text,22))))),3,'a fresh batch of three: accepted + ignored = submitted');
select is(pg_temp.total(pg_temp.settle(pg_temp.msg3(jsonb_build_array(pg_temp.rep(current_setting('w.a1'),23),pg_temp.rep(gen_random_uuid()::text,24),
  pg_temp.rep(current_setting('w.a2'),25,jsonb_build_object('settledAt',pg_temp.now_ms()-2678400000)))))),3,
  'accepted + ignored equals the number submitted when one is unknown and one is expired');
select is((select count(*)::int from atum_private.work_settlements where request_id=pg_temp.rid(25)),0,'an expired report (settledAt older than the 30 day retention) is not stored');
select is(pg_temp.settle(pg_temp.msg3(jsonb_build_array(pg_temp.rep(current_setting('w.a2'),26,jsonb_build_object('settledAt',pg_temp.now_ms()-2678400000)))))->>'ignored','1','... and is counted ignored, so the Mac clears it');
-- A lost response retried across the retention boundary: stored on time, the retry arrives after 30 days.
select pg_temp.settle(pg_temp.msg3(jsonb_build_array(pg_temp.rep(current_setting('w.a2'),27,jsonb_build_object('settledAt',pg_temp.now_ms()-86400000)))));
select is((select count(*)::int from atum_private.work_settlements where request_id=pg_temp.rid(27)),1,'the report was stored the first time (its response was lost)');
update atum_private.work_settlements set received_at=clock_timestamp()-interval '31 days',settled_ms=settled_ms-2678400000 where request_id=pg_temp.rid(27); -- 31 days later
create temporary table late on commit drop as select pg_temp.settle(pg_temp.msg3(jsonb_build_array(pg_temp.rep(current_setting('w.a2'),27,jsonb_build_object('settledAt',pg_temp.now_ms()-86400000-2678400000))))) r;
select is((select (r->>'accepted')||'/'||(r->>'ignored') from late),'0/1','the late retry is ignored, never accepted and then pruned in the same call');
select is((select count(*)::int from atum_private.work_settlements where request_id=pg_temp.rid(27)),0,'the expired row is gone');
select is(pg_temp.ids(pg_temp.read()) @> jsonb_build_array(pg_temp.rid(27)),false,'... and the agent does not read it');
select is((select count(*)::int from atum_private.work_settlements where request_id=pg_temp.rid(20)),1,'a fresh report is untouched by the pruning');

-- ── Device revocation: the stops are reported, and read, after the device is revoked ────────────────────────────────
select is(pg_temp.err(format('select atum.device_service_revoke(%L,%L)',current_setting('w.owner'),current_setting('w.dev'))),'no error','the owner revokes the Mac');
select is(pg_temp.settle(pg_temp.msg(jsonb_build_array(pg_temp.rep(current_setting('w.a1'),9,'{"scope":"route","outcome":"nothing_started"}')),3))->>'accepted','1',
  'a revoked Mac can still report its stops (that is when they matter)');
select is((select s->>'outcome' from jsonb_array_elements(pg_temp.read()->'settlements') s where s->>'requestId'=pg_temp.rid(9)),'nothing_started','... and the agent reads it');
select ok(pg_temp.ids(pg_temp.read()) @> jsonb_build_array(pg_temp.rid(1)),'earlier reports stay readable on a revoked Mac');

-- ── Retention and erasure ───────────────────────────────────────────────────────────────────────────────────────────
update atum_private.work_settlements set received_at=clock_timestamp()-interval '31 days' where request_id=pg_temp.rid(2);
select pg_temp.settle(pg_temp.msg(jsonb_build_array(pg_temp.rep(current_setting('w.a1'),10)),3));
select is((select count(*)::int from atum_private.work_settlements where request_id=pg_temp.rid(2)),0,'a report older than 30 days is dropped on the Mac''s next report');
select is((select count(*)::int from atum_private.work_settlements where request_id=pg_temp.rid(1)),1,'a recent one stays');
delete from atum_private.agent_home_mac_executor_keys where device_service_id=current_setting('w.dev')::uuid; -- other features' rows; their own erasure handles them
delete from atum_private.device_services where device_service_id=current_setting('w.dev')::uuid;
select is((select count(*)::int from atum_private.work_settlements),0,'deleting the device (erasure) removes its settlement reports');

select * from finish();
rollback;
