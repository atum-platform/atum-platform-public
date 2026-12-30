-- Agent home 2.3: operation-free publication admission, replay and move barrier.
begin;
create extension if not exists pgtap with schema extensions;
set search_path=public,extensions;
select no_plan();

create function pg_temp.err(p_sql text) returns text language plpgsql as $fn$
declare v_state text; v_message text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_message=message_text;
  return v_state||':'||v_message;
end $fn$;

create temporary sequence unledgered_replay_sequence;
create function pg_temp.replay() returns jsonb language plpgsql as $fn$
declare v_sequence bigint:=nextval('unledgered_replay_sequence');
  v_now bigint:=floor(extract(epoch from clock_timestamp())*1000)::bigint;
begin
  return jsonb_build_object('commandId',gen_random_uuid(),'sequence',v_sequence,'issuedAt',v_now-1000,
    'expiresAt',v_now+300000,'nonce',lpad(v_sequence::text,43,'U'));
end $fn$;

select set_config('u.owner',atum.matrix_resolve_principal('https://unledgered.test/','OWNER')->>'principal',false);
select set_config('u.agent',atum.matrix_assign_agent(current_setting('u.owner')::uuid,
  'https://unledgered.test/','agent','@agent:unledgered.test')::text,false);
select atum.matrix_human_user_record(current_setting('u.owner')::uuid,'https://unledgered.test/',
  'OWNER','@owner:unledgered.test');
select set_config('u.executor','30000000-0000-4000-8000-000000000001',false);
select set_config('u.device_a','30000000-0000-4000-8000-000000000002',false);
select set_config('u.device_b','30000000-0000-4000-8000-000000000003',false);
select set_config('u.begin',atum.matrix_local_executor_begin(current_setting('u.owner')::uuid,
  current_setting('u.executor')::uuid,'enroll',current_setting('u.agent')::uuid,'MAC-UNLEDGERED-A')::text,false);
select atum.matrix_executor_finish(current_setting('u.owner')::uuid,current_setting('u.executor')::uuid,
  (current_setting('u.begin')::jsonb->>'operationId')::uuid,'UnledgeredA',clock_timestamp()+interval '1 hour');

insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
  identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
  matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state)
select current_setting('u.device_a')::uuid,current_setting('u.owner')::uuid,'Unledgered A','26.6.2',
  identity_key,atum_private.key_id(identity_key),approval_key,atum_private.key_id(approval_key),
  '@owner:unledgered.test',current_setting('u.begin')::jsonb->>'deviceId',
  'aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,array['terminal'],array['test-controller'],'active'
from (values(decode(repeat('61',91),'hex'),decode(repeat('62',91),'hex'))) keys(identity_key,approval_key);
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
  identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
  matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state)
select current_setting('u.device_b')::uuid,current_setting('u.owner')::uuid,'Unledgered B','26.6.2',
  identity_key,atum_private.key_id(identity_key),approval_key,atum_private.key_id(approval_key),
  '@owner:unledgered.test','MAC-UNLEDGERED-B','aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,
  array['terminal'],array['test-controller'],'active'
from (values(decode(repeat('71',91),'hex'),decode(repeat('72',91),'hex'))) keys(identity_key,approval_key);

select set_config('u.grant',atum.matrix_executor_lease(current_setting('u.owner')::uuid,
  jsonb_build_object('operation','acquire','executorId',current_setting('u.executor'),'protocol',2))::text,false);
select set_config('u.home',atum.matrix_agent_home_read(current_setting('u.owner')::uuid,
  current_setting('u.agent')::uuid)->>'homeId',false);
select set_config('u.signer',(select identity_key_id from atum_private.device_services
  where device_service_id=current_setting('u.device_a')::uuid),false);
select set_config('u.signer_b',(select identity_key_id from atum_private.device_services
  where device_service_id=current_setting('u.device_b')::uuid),false);

create function pg_temp.lease_fence() returns jsonb language sql as $fn$
  select jsonb_build_object('ownerUserId','@owner:unledgered.test',
    'agentPrincipal',current_setting('u.agent'),'homeId',current_setting('u.home'),
    'homeEpoch',p.home_epoch,'executorTerm',g.generation,'leaseId',l.token,
    'leaseExpiresAtPlatform',floor(extract(epoch from l.expires_at)*1000)::bigint)
  from atum_private.agent_home_placements p
  join atum_private.matrix_executor_leases l on l.agent=p.agent_principal
  join atum_private.cloud_lease_generations g on g.agent=p.agent_principal
  where p.home_id=current_setting('u.home')::uuid
$fn$;


select set_config('n.assistant',(select id::text from atum.assistants where principal=current_setting('u.agent')::uuid),false);
create function pg_temp.claim(f jsonb, device text, key text) returns jsonb language sql as $$
 select atum.matrix_agent_job_fire(current_setting('u.owner')::uuid,current_setting('n.assistant')::uuid,
 jsonb_build_object('meta',jsonb_build_object('signer','mac_executor','signerKeyId',key,'deviceServiceId',device),
 'home',f,'request',jsonb_build_object('profile','atum.controller-job-fire/1','operation','claim','leaseToken',f->>'leaseId')),key,true)
$$;
insert into atum_private.agent_routine_inventory(agent,owner,assistant,home_generation,schedule_count,schedules_digest)
values(current_setting('u.agent')::uuid,current_setting('u.owner')::uuid,current_setting('n.assistant')::uuid,0,0,repeat('a',64));
-- Fixture activation models an already managed generation; no new recurrence calculation.
update atum_private.agent_routine_seed_settings set enabled=false where agent is null;
select atum.matrix_agent_routine_mutate(current_setting('u.owner')::uuid,current_setting('n.assistant')::uuid,
 jsonb_build_object('operation','create','requestId',gen_random_uuid(),'title','Mac job','instruction','Summarize.',
 'schedule',jsonb_build_object('kind','daily','hour',9,'minute',30),'timezone','Asia/Ho_Chi_Minh','enabled',true,'notifications',true));
update atum_private.agent_routines set next_run_at=clock_timestamp()-interval '1 minute' where agent=current_setting('u.agent')::uuid;
update atum_private.agent_jobs set execution_generation=1,clock_state='external' where agent=current_setting('u.agent')::uuid;
select atum_private.agent_job_arm_reconcile(job_id) from atum_private.agent_jobs where agent=current_setting('u.agent')::uuid;
create temp table first_claim as select pg_temp.claim(pg_temp.lease_fence(),current_setting('u.device_a'),current_setting('u.signer')) r;
select is((select r#>>'{fire,arm,state}' from first_claim),'claimed','current Mac claims the durable arm');
select is(pg_temp.claim(pg_temp.lease_fence(),current_setting('u.device_a'),current_setting('u.signer'))#>>'{fire,arm,armId}',
 (select r#>>'{fire,arm,armId}' from first_claim),'same term replay returns the same arm');
select is(pg_temp.claim(pg_temp.lease_fence(),current_setting('u.device_a'),current_setting('u.signer'))->>'operation','claimed','current Mac accepted by shared arm path');
select is(pg_temp.claim(jsonb_set(pg_temp.lease_fence(),'{homeEpoch}','0'),current_setting('u.device_a'),current_setting('u.signer'))#>>'{detail,reason}','stale_home_epoch','stale epoch refused');
select is(pg_temp.claim(jsonb_set(pg_temp.lease_fence(),'{leaseId}',to_jsonb(gen_random_uuid())),current_setting('u.device_a'),current_setting('u.signer'))#>>'{detail,reason}','wrong_lease','wrong lease refused');
select is(pg_temp.claim(pg_temp.lease_fence(),current_setting('u.device_b'),current_setting('u.signer_b'))#>>'{detail,reason}','wrong_signer_location','other owner Mac refused');
select ok(not has_function_privilege('authenticated','atum.matrix_agent_job_fire(uuid,uuid,jsonb,text,boolean)','EXECUTE'),'client cannot assert signature validity');
select is(pg_temp.claim(jsonb_set(pg_temp.lease_fence(),'{leaseExpiresAtPlatform}','0'),current_setting('u.device_a'),current_setting('u.signer'))#>>'{detail,reason}','lease_expired','stale platform expiry refused');

-- Real model reservation and grant path; no enrollment exists for this Mac.
insert into atum.cloud_trial_offers(version,disclosure_version,enabled,model_alias,model_micro_protons,compute_seconds,concurrent_tasks)
 values(384,1,true,'default',3000,120,1);
select atum.cloud_trial_decide(current_setting('u.owner')::uuid,gen_random_uuid(),'accept',384,1);
insert into atum_private.cloud_dispatch_policy(model_ceiling_micro_protons,compute_seconds,aliases) values(600,60,'["default"]');
create function pg_temp.envelope(req jsonb) returns jsonb language sql as $$
 select jsonb_build_object('meta',jsonb_build_object('signer','mac_executor','signerKeyId',current_setting('u.signer'),
   'deviceServiceId',current_setting('u.device_a')),'home',pg_temp.lease_fence(),'request',req)
$$;
create function pg_temp.occ(req jsonb) returns jsonb language sql as $$
 select atum.matrix_agent_job_occurrence(current_setting('u.owner')::uuid,current_setting('n.assistant')::uuid,
   pg_temp.envelope(req),current_setting('u.signer'),true)
$$;
create function pg_temp.op(op text) returns jsonb language sql as $$
 select jsonb_build_object('operation',op,'executorId',current_setting('u.executor'),'protocol',3,
   'occurrenceId',current_setting('n.occ')) || case when op='dispatch' then jsonb_build_object('leaseToken',pg_temp.lease_fence()->>'leaseId')
   when op='complete' then '{"outcome":"uncertain","usage":{"computeSeconds":1}}'::jsonb
   else jsonb_build_object('publishedEvent','$n7-result') end
$$;
create temp table occurrence_claim as
 select pg_temp.occ(jsonb_build_object('operation','claim','executorId',current_setting('u.executor'),'protocol',3,
   'leaseToken',pg_temp.lease_fence()->>'leaseId','scheduleId',r#>>'{fire,jobId}',
   'occurrenceAt',(r#>>'{fire,arm,occurrenceAt}')::bigint,'definitionDigest',r#>>'{fire,definitionDigest}',
   'catchupWindowMs',7200000,'roomId','!n7:test')) r from first_claim;
select set_config('n.occ',(select r->>'occurrenceId' from occurrence_claim),false);
select is((select r->>'state' from occurrence_claim),'claimed','Mac claims existing occurrence ledger');
select set_config('n.pre_dispatch',pg_temp.envelope(pg_temp.op('dispatch'))::text,false);
update atum_private.agent_home_placements set home_epoch=home_epoch+1 where home_id=current_setting('u.home')::uuid;
select is(atum.matrix_agent_job_occurrence(current_setting('u.owner')::uuid,current_setting('n.assistant')::uuid,
 current_setting('n.pre_dispatch')::jsonb,current_setting('u.signer'),true)->>'code','lease_lost','move between claim and dispatch fences old envelope');
select is(pg_temp.occ(pg_temp.op('dispatch'))#>>'{detail,reason}','stale_home_epoch','new envelope cannot authorize old occurrence');
update atum_private.agent_home_placements set home_epoch=home_epoch-1 where home_id=current_setting('u.home')::uuid;
-- Three contenders for the same occurrence: two Mac retries plus the authenticated cloud adapter.
-- Owner serialization orders all of them. CI runs every test file on ONE shared database, so by
-- default they contend sequentially inside this file's transaction (nothing is committed). The
-- native harness passes -v n7_concurrent=1 on its disposable database for three real sessions.
insert into atum_private.cloud_disclosures(kind,version,active) values('cloud',1,true);
insert into atum_private.cloud_controllers(id,active,capacity) values('38400000-0000-4000-8000-000000000001',true,2);
insert into atum_private.cloud_controller_credentials(controller,digest) values('38400000-0000-4000-8000-000000000001',repeat('c',64));
create temp table cloud_enrollment as select atum.cloud_enrollment_create(current_setting('u.owner')::uuid,
 jsonb_build_object('requestId',gen_random_uuid(),'kind','cloud','agentPrincipal',current_setting('u.agent'),
 'ownerDevice','OWNER','disclosureVersion',1)) r;
select set_config('n.cloud_executor',(select r#>>'{enrollment,executorId}' from cloud_enrollment),false);
create temp table cloud_session as select atum.cloud_controller_session_begin('38400000-0000-4000-8000-000000000001',
 current_setting('n.cloud_executor')::uuid,repeat('c',64),'create') r;
select atum.cloud_controller_session_finish('38400000-0000-4000-8000-000000000001',current_setting('n.cloud_executor')::uuid,
 repeat('c',64),(select (r->>'operationId')::uuid from cloud_session),'N7Cloud',clock_timestamp()+interval '30 minutes');
select atum.cloud_enrollment_handoff(current_setting('u.owner')::uuid,(select (r#>>'{enrollment,enrollmentId}')::uuid from cloud_enrollment),'OWNER');
select atum.cloud_enrollment_trust('38400000-0000-4000-8000-000000000001',current_setting('n.cloud_executor')::uuid,
 '{"report":"trusted","crossSigned":true,"backupReadable":true}');
create function atum_private.n7_race_call(owner_id uuid,assistant_id uuid,input jsonb,key_id text,cloud_executor uuid default null)
returns jsonb language plpgsql as $$
begin
 if cloud_executor is not null then
   return atum.cloud_controller_occurrence('38400000-0000-4000-8000-000000000001',repeat('c',64),cloud_executor,
     jsonb_set(input->'request','{executorId}',to_jsonb(cloud_executor)));
 end if;
 return atum.matrix_agent_job_occurrence(owner_id,assistant_id,input,key_id,true);
exception when others then return jsonb_build_object('denied',sqlstate);
end $$;
create temp table race_results (r jsonb);
\if :{?n7_concurrent}
create extension if not exists dblink with schema extensions;
select dblink_connect('mac1','host=127.0.0.1 port='||current_setting('port')||' dbname=postgres');
select dblink_connect('mac2','host=127.0.0.1 port='||current_setting('port')||' dbname=postgres');
select dblink_connect('cloud','host=127.0.0.1 port='||current_setting('port')||' dbname=postgres');
-- Publish fixtures before remote calls; retain the pgtap session and temporary tables.
commit;
begin;
select atum_private.cloud_owner_serial(current_setting('u.owner')::uuid);
select dblink_send_query(conn,format('select atum_private.n7_race_call(%L::uuid,%L::uuid,%L::jsonb,%L,%L::uuid)',
 current_setting('u.owner'),current_setting('n.assistant'),pg_temp.envelope(pg_temp.op('dispatch')),
 current_setting('u.signer'),case when conn='cloud' then current_setting('n.cloud_executor') end))
 from unnest(array['mac1','mac2','cloud']) conn;
commit;
insert into race_results select r from dblink_get_result('mac1') as t(r jsonb);
insert into race_results select r from dblink_get_result('mac2') as t(r jsonb);
insert into race_results select r from dblink_get_result('cloud') as t(r jsonb);
select dblink_disconnect(conn) from unnest(array['mac1','mac2','cloud']) conn;
begin;
\else
insert into race_results select atum_private.n7_race_call(current_setting('u.owner')::uuid,current_setting('n.assistant')::uuid,
  pg_temp.envelope(pg_temp.op('dispatch')),current_setting('u.signer'),case when conn='cloud' then current_setting('n.cloud_executor')::uuid end)
  from unnest(array['mac1','mac2','cloud']) with ordinality c(conn,n) order by n;
\endif
select is((select count(*) from race_results where r->>'state'='dispatched'),1::bigint,'contending cloud and Mac dispatches yield exactly one dispatch');
select is((select count(*) from race_results where r ? 'denied'),2::bigint,'cloud contender and duplicate Mac dispatch lose without new grant');
create temp table dispatched as select r from race_results where r->>'state'='dispatched';
select is((select r->>'state' from dispatched),'dispatched','Mac dispatch issues actual model grant');
select is((select count(*) from atum_private.cloud_model_grants where invocation=current_setting('n.occ')::uuid),1::bigint,'one grant on the original occurrence ledger');
select ok((select enrollment is null and controller is null from atum_private.cloud_model_grants where invocation=current_setting('n.occ')::uuid),'Mac grant has no synthetic enrollment or controller');
select isnt(pg_temp.err($q$select pg_temp.occ(pg_temp.op('dispatch'))$q$),'no error','dispatch retry cannot mint a second grant');
create function pg_temp.redeem() returns jsonb language sql as $$
 select atum.matrix_agent_job_model_grant_check(current_setting('u.owner')::uuid,current_setting('n.assistant')::uuid,
 pg_temp.envelope(jsonb_build_object('tokenDigest',(select encode(extensions.digest(r#>>'{grants,model,token}','sha256'),'hex') from dispatched))),current_setting('u.signer'),true)
$$;
select is(pg_temp.redeem()->>'state','active','signed current Mac redeems model grant through native policy');
savepoint expired_grant;
update atum_private.cloud_model_grants set expires_at=clock_timestamp()-interval '1 second' where invocation=current_setting('n.occ')::uuid;
select is(pg_temp.redeem()->>'state','revoked','expired Mac grant refused');
rollback to expired_grant;
select is(atum.matrix_agent_job_model_grant_check(current_setting('u.owner')::uuid,current_setting('n.assistant')::uuid,
 pg_temp.envelope(jsonb_build_object('tokenDigest',repeat('f',64))),current_setting('u.signer'),true)->>'state','revoked','unowned token refused');
select is(atum.matrix_agent_job_store_binding(current_setting('u.owner')::uuid,
 (select encode(extensions.digest(r#>>'{grants,model,token}','sha256'),'hex') from dispatched))->>'conversationId',
 (select room from atum_private.cloud_occurrences where id=current_setting('n.occ')::uuid),'Mac Store binding uses occurrence room');
savepoint foreign_grant;
update atum_private.cloud_model_grants set owner=(atum.matrix_resolve_principal('https://unledgered.test/','FOREIGN')->>'principal')::uuid
 where invocation=current_setting('n.occ')::uuid;
select is(pg_temp.redeem()->>'state','revoked','a different owner cannot redeem the foreign occurrence grant');
rollback to foreign_grant;
savepoint mac_billing;
select is(atum.cloud_admission_model_reserve((pg_temp.redeem()->>'reservationId')::uuid,'n7a4-call','default',100)->>'state','reserved','Mac grant reservation admits a model call');
select is(atum.cloud_admission_charge((pg_temp.redeem()->>'reservationId')::uuid,'n7a4-call',50)->>'state','charged','Mac call billed against occurrence');
select is(atum.cloud_admission_charge((pg_temp.redeem()->>'reservationId')::uuid,'n7a4-call',50)->>'state','charged','charge retry idempotent');
select is((select count(*) from atum.cloud_admission_model_calls where reservation=(pg_temp.redeem()->>'reservationId')::uuid and request_key='n7a4-call'),1::bigint,'one billing row per admission');
select is((select charged_micro_protons from atum.cloud_admission_model_calls where reservation=(pg_temp.redeem()->>'reservationId')::uuid and request_key='n7a4-call'),50::bigint,'retry did not double bill');
rollback to mac_billing;
select set_config('n.pre_settle',pg_temp.envelope(pg_temp.op('complete'))::text,false);
update atum_private.agent_home_placements set home_epoch=home_epoch+1 where home_id=current_setting('u.home')::uuid;
select is(pg_temp.redeem()->>'code','lease_lost','move revokes grant use');
select is(atum.matrix_agent_job_occurrence(current_setting('u.owner')::uuid,current_setting('n.assistant')::uuid,
 current_setting('n.pre_settle')::jsonb,current_setting('u.signer'),true)->>'code','lease_lost','move between dispatch and settlement fences old request');
select is(pg_temp.occ(pg_temp.op('complete'))->>'code','lease_lost','fresh signer cannot settle earlier placement work');
select is((select state from atum_private.cloud_occurrences where id=current_setting('n.occ')::uuid),'dispatched','fenced settlement does not erase uncertain execution');
update atum_private.agent_home_placements set home_epoch=home_epoch-1 where home_id=current_setting('u.home')::uuid;
create temp table settled as select pg_temp.occ(pg_temp.op('complete')) r;
select is((select r->>'outcome' from settled),'uncertain','uncertain outcome is retained');
select is(pg_temp.occ(pg_temp.op('complete')),(select r from settled),'settlement replay is an exact no-op');
select is((select count(*) from atum_private.cloud_invocation_outcomes where invocation=current_setting('n.occ')::uuid),1::bigint,'exactly one outcome settles');
select is(pg_temp.redeem()->>'state','revoked','completed occurrence cannot redeem');
select is(pg_temp.occ(pg_temp.op('published'))->>'publishedEvent','$n7-result','delivery receipt is durable');
select ok(not has_function_privilege('authenticated','atum.matrix_agent_job_occurrence(uuid,uuid,jsonb,text,boolean)','EXECUTE')
 and not has_function_privilege('anon','atum.matrix_agent_job_model_grant_check(uuid,uuid,jsonb,text,boolean)','EXECUTE')
 and has_function_privilege('service_role','atum.matrix_agent_job_model_grant_check(uuid,uuid,jsonb,text,boolean)','EXECUTE'),
 'occurrence and redemption RPCs are service-only');
select set_config('n.before_move',pg_temp.lease_fence()::text,false);
update atum_private.agent_home_placements set home_epoch=home_epoch+1 where home_id=current_setting('u.home')::uuid;
select is(pg_temp.claim(current_setting('n.before_move')::jsonb,current_setting('u.device_a'),current_setting('u.signer'))#>>'{detail,reason}','stale_home_epoch','move after claim fences subsequent arm requests');
select is((select count(*) from atum_private.agent_job_arms where agent=current_setting('u.agent')::uuid and state='claimed'),1::bigint,'denials created no second claim');
select is(pg_temp.claim(jsonb_set(pg_temp.lease_fence(),'{executorTerm}','999'),current_setting('u.device_a'),current_setting('u.signer'))#>>'{detail,reason}',
 'stale_executor_term','stale term retains typed D1 reason');
select is(pg_temp.claim(jsonb_set(pg_temp.lease_fence(),'{executorTerm}','999'),current_setting('u.device_a'),current_setting('u.signer'))->>'code',
 'lease_lost','stale term maps to the closed S0 code');
select set_config('u.move',gen_random_uuid()::text,false);
select is(atum.agent_home_move_request(current_setting('u.owner')::uuid,current_setting('u.agent')::uuid,
 jsonb_build_object('moveId',current_setting('u.move'),'idempotencyKey',gen_random_uuid(),'intent','manual',
 'target',jsonb_build_object('kind','mac','deviceServiceId',current_setting('u.device_b')),
 'expectedHomeEpoch',(select home_epoch from atum_private.agent_home_placements where home_id=current_setting('u.home')::uuid),
 'expectedPlacementRevision',(select placement_revision from atum_private.agent_home_placements where home_id=current_setting('u.home')::uuid)))->>'outcome',
 'requested','native D1 move request is accepted');
select is(atum.agent_home_move_drain_ack(current_setting('u.owner')::uuid,current_setting('u.agent')::uuid,
 jsonb_build_object('moveId',current_setting('u.move'),'result','quiesced',
 'fence',pg_temp.lease_fence()||jsonb_build_object('operation',jsonb_build_object('kind','invocation','id',gen_random_uuid())),
 'replay',pg_temp.replay(),'signerKeyId',current_setting('u.signer'),'signatureValid',true))->>'outcome',
 'draining','native drain closes the admission boundary');
select is(pg_temp.claim(pg_temp.lease_fence(),current_setting('u.device_a'),current_setting('u.signer'))#>>'{detail,reason}',
 'move_in_progress','draining retains D1 reason');
select is(pg_temp.claim(pg_temp.lease_fence(),current_setting('u.device_a'),current_setting('u.signer'))->>'code',
 'lease_lost','draining maps to S0 lease_lost');
-- Signed HTTP admission uses the same durable replay tuple as D1.
select set_config('n.replay',pg_temp.replay()::text,false);
select is(atum.matrix_agent_job_replay_admit(current_setting('u.owner')::uuid,current_setting('n.assistant')::uuid,
 current_setting('u.device_a')::uuid,current_setting('u.signer'),true,current_setting('n.replay')::jsonb),
 'accepted','N7a3 admits a fresh verified signature tuple');
select is(atum.matrix_agent_job_replay_admit(current_setting('u.owner')::uuid,current_setting('n.assistant')::uuid,
 current_setting('u.device_a')::uuid,current_setting('u.signer'),true,current_setting('n.replay')::jsonb),
 'replayed','N7a3 refuses the same tuple durably');
select is(atum.matrix_agent_job_replay_admit(current_setting('u.owner')::uuid,current_setting('n.assistant')::uuid,
 current_setting('u.device_a')::uuid,current_setting('u.signer'),true,
 pg_temp.replay()||jsonb_build_object('expiresAt',1)), 'signature_expired','N7a3 checks database time too');
select ok(not has_function_privilege('authenticated',
 'atum.matrix_agent_job_replay_admit(uuid,uuid,uuid,text,boolean,jsonb)','EXECUTE'),'N7a3 replay admission is service-only');
select matches(pg_temp.err(format('select atum.matrix_agent_job_replay_admit(%L,%L,%L,%L,false,%L)',
 current_setting('u.owner'),current_setting('n.assistant'),current_setting('u.device_a'),current_setting('u.signer'),pg_temp.replay())),
 'matrix_denied','N7a3 requires server signature assertion');
select * from finish();
rollback;
