\set ON_ERROR_STOP on
begin;
select set_config('g.owner',atum.matrix_resolve_principal('https://g12.invalid','G12OWNER')->>'principal',false);
select set_config('g.agent',atum.matrix_assign_agent(current_setting('g.owner')::uuid,'https://g12.invalid','g12-agent','@g12:g12.invalid')::text,false);
commit;
-- Persist fixture IDs for independent concurrent sessions.
create table public.g12_fixture as select current_setting('g.owner')::uuid owner,current_setting('g.agent')::uuid agent;
create function public.g12_assert(ok boolean,label text) returns void language plpgsql as $$ begin
 if ok is distinct from true then raise exception 'G12 FAIL %',label; end if; raise notice 'G12 OK %',label; end $$;
create function public.g12_refused(q text,label text) returns void language plpgsql as $$ begin
 begin execute q; exception when others then
 if label in ('lease token acquisition','executor session acquisition','invocation acquisition','occurrence acquisition','routine acquisition','claimed invocation dispatch','claimed occurrence dispatch','moving queue claim','drain denies new intake') and sqlerrm<>'runtime_fenced' then raise exception 'wrong claim refusal: %',sqlerrm; end if;
 if label='concurrent/stale begin' and sqlerrm<>'runtime_stale' then raise exception 'wrong refusal: %',sqlerrm; end if;
 raise notice 'G12 OK % refused: %',label,sqlerrm; return; end;
 raise exception 'G12 FAIL % accepted',label; end $$;
select public.g12_assert((atum.agent_runtime_read(owner,agent)->>'generation')='0','inert default') from public.g12_fixture;
select public.g12_assert(not exists(select 1 from atum_private.agent_runtime),'no backfill');
grant select on public.g12_fixture to service_role;
-- Two real agents, with one deliberately left unregistered/controller-only.
select set_config('g.other_owner',atum.matrix_resolve_principal('https://g12.invalid','G12OTHER')->>'principal',false);
select set_config('g.other',atum.matrix_assign_agent(current_setting('g.other_owner')::uuid,'https://g12.invalid','g12-other','@other:g12.invalid')::text,false);
create table public.g12_agents as select owner,agent from public.g12_fixture union all select current_setting('g.other_owner')::uuid,current_setting('g.other')::uuid;
insert into atum_private.cloud_controllers(id,capacity) values('45400000-0000-4000-8000-000000000010',10);
insert into atum.matrix_executors(id,owner,agent,device,operation_id,state)
 select gen_random_uuid(),owner,agent,'G12-'||agent,gen_random_uuid(),'active' from public.g12_agents;
insert into atum_private.cloud_enrollments(owner,agent,kind,executor,controller,request_id,request_hash,disclosure_version,state,trust)
 select a.owner,a.agent,'cloud',e.id,'45400000-0000-4000-8000-000000000010',gen_random_uuid(),repeat('d',64),1,'active','trusted' from public.g12_agents a join atum.matrix_executors e on e.agent=a.agent;
insert into atum_private.matrix_executor_leases(agent,owner,executor,device,acquired_at,expires_at,token)
 select agent,owner,id,device,clock_timestamp()-interval '1 hour',clock_timestamp()+interval '1 hour',gen_random_uuid() from atum.matrix_executors;
insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,fence,state,expires_at)
 select '!g12:g12.invalid','$claim-'||agent,agent,owner,id,repeat('e',64),'OWNER',device,gen_random_uuid(),'dispatched',clock_timestamp()-interval '1 minute' from atum.matrix_executors;
insert into atum_private.cloud_occurrences(owner,agent,executor,schedule_id,occurrence_at_ms,definition_digest,catchup_window_ms,room,state,expires_at)
 select owner,agent,id,'g12',1,repeat('f',64),120000,'!g12:g12.invalid','dispatched',clock_timestamp()-interval '1 minute' from atum.matrix_executors;
insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,fence,state,expires_at)
 select room,event||'-claimed',agent,owner,executor,request_hash,sender_device,agent_device,gen_random_uuid(),'claimed',expires_at from atum.matrix_invocations;
insert into atum_private.cloud_occurrences(owner,agent,executor,schedule_id,occurrence_at_ms,definition_digest,catchup_window_ms,room,state,expires_at)
 select owner,agent,executor,'g12claimed',3,definition_digest,catchup_window_ms,room,'claimed',expires_at from atum_private.cloud_occurrences;
insert into auth.users(id) values('45400000-0000-4000-8000-000000000099');
insert into atum.assistants(id,owner_user_id,display_name) values('45400000-0000-4000-8000-000000000098','45400000-0000-4000-8000-000000000099','Fixture');
insert into atum_private.agent_routines(owner,assistant,agent,title,instruction,schedule,timezone,enabled,notifications)
 select owner,'45400000-0000-4000-8000-000000000098',agent,'Fixture','Fixture','{"kind":"daily","hour":8,"minute":0}','UTC',true,false from public.g12_agents;
-- Real pending sweep offers for BOTH agents, before handover; no trigger mocks.
insert into atum_private.cloud_occurrences(owner,agent,executor,schedule_id,occurrence_at_ms,definition_digest,catchup_window_ms,room,state,expires_at,kind,execution_home,outcome,transaction_id,sweep_settings_revision,sweep_policy_version,sweep_claim_request,sweep_claim_fingerprint,sweep_result_fingerprint,sweep_settlement_request_hash,sweep_terminal_disposition,sweep_receipt_id,sweep_settlement_result,sweep_outbox_id)
 select owner,agent,id,'sys_followup_sweep_v1',2,repeat('f',64),120000,'!g12:g12.invalid','completed',clock_timestamp()-interval '1 minute','followup_sweep','mac','answered',gen_random_uuid(),1,1,gen_random_uuid(),repeat('a',64),repeat('b',64),repeat('c',64),'offer',gen_random_uuid(),'{"disposition":"offer","publication":{"state":"queued"}}',gen_random_uuid() from atum.matrix_executors;
insert into atum_private.agent_sweep_findings(owner,finding_hash,agent,occurrence,state,expires_at)
 select owner,encode(sha256(convert_to(agent::text,'UTF8')),'hex'),agent,id,'pending',clock_timestamp()+interval '1 hour' from atum_private.cloud_occurrences where kind='followup_sweep';
insert into atum_private.agent_home_placements(home_id,owner_principal,agent_principal,location_kind,home_epoch,placement_revision,selected_generation,rollback_floor_generation)
 select gen_random_uuid(),owner,agent,'cloud',1,1,1,1 from public.g12_agents;
insert into atum_private.agent_home_publication_outbox(outbox_id,home_id,owner_principal,agent_principal,home_epoch,executor_term,lease_id,operation_kind,operation_id,placement_revision,room_id,transaction_id,payload_sha256,state)
 select o.sweep_outbox_id,h.home_id,o.owner,o.agent,1,1,gen_random_uuid(),'job',o.id,1,o.room,o.transaction_id::text,repeat('a',64),'queued'
 from atum_private.cloud_occurrences o join atum_private.agent_home_placements h on h.agent_principal=o.agent where o.kind='followup_sweep';
update atum_private.matrix_executor_leases set expires_at=clock_timestamp()-interval '1 minute';
set role service_role;
select atum.agent_runtime_configure(owner,agent,'45400000-0000-4000-8000-000000000001','45400000-0000-4000-8000-000000000003','hermes:test','/agents/g12','g12-credentials') from public.g12_fixture;
select atum.agent_runtime_host_register('45400000-0000-4000-8000-000000000001','45400000-0000-4000-8000-000000000003',repeat('a',64));
reset role;
-- Prod-shaped pending obligations predate the first explicit handover.
-- On post-0466 schemas, this synthetic registrar-free fixture starts prepared.
-- Real operator imports, identity checks and pending cutovers have their own
-- 0466 suite; do not make the G12 concurrency proof depend on live MAS custody.
do $$ begin
 if to_regprocedure('atum.agent_ratelimit_record(uuid,uuid,bigint,text)') is not null then
   update atum_private.agent_runtime r set ratelimit_override_receipt=jsonb_build_object(
     'matrix_user',a.matrix_user,'override',jsonb_build_object('messages_per_second',0,'burst_count',0),'cleanup','complete')
   from atum.matrix_agents a where a.principal=r.agent;
 end if;
end $$;
insert into atum_private.cloud_agent_queue(owner_principal,agent_principal,source,room_id,event_id,request_hash,origin_kind,sender_device,state)
 select owner,agent,'matrix','!g12:g12.invalid','$g12',repeat('a',64),'other','OWNER','queued' from public.g12_fixture;
insert into atum_private.cloud_agent_outbox(outbox_id,owner_principal,agent_principal,kind,body_sha256,body_key,transaction_id,lease_generation,state)
 select gen_random_uuid(),owner,agent,'answer',repeat('b',64),'g12/test',gen_random_uuid(),1,'committed' from public.g12_fixture;
set role service_role;
select atum.agent_runtime_begin(owner,agent,0,'hermes','45400000-0000-4000-8000-000000000001') from public.g12_fixture;
reset role;
select public.g12_refused(format('select atum.agent_runtime_begin(%L,%L,0,''hermes'',''45400000-0000-4000-8000-000000000001'')',owner,agent),'concurrent/stale begin') from public.g12_fixture;
select public.g12_refused(format('select atum.agent_runtime_guard(%L,%L,''controller'',0,null)',owner,agent),'moving denies old generation') from public.g12_fixture;
select public.g12_refused('update atum_private.cloud_agent_queue set state=''taken''','moving queue claim');
-- Arrival after begin must be included exactly once by finish.
insert into atum_private.cloud_agent_queue(owner_principal,agent_principal,source,room_id,event_id,request_hash,origin_kind,sender_device,state)
 select owner,agent,'matrix','!g12:g12.invalid','$during',repeat('c',64),'other','OWNER','queued' from public.g12_fixture;
update atum_private.matrix_executor_leases set expires_at=clock_timestamp()-interval '30 seconds';
update atum.matrix_executors set updated_at=clock_timestamp();
update atum_private.agent_routines set notifications=not notifications,revision=revision+1;
update atum.matrix_invocations set expires_at=clock_timestamp()-interval '30 seconds';
update atum_private.cloud_occurrences set expires_at=clock_timestamp()-interval '30 seconds';
select public.g12_refused('update atum_private.matrix_executor_leases set token=gen_random_uuid()','lease token acquisition');
select public.g12_refused('update atum.matrix_executors set state=''rotating''','executor session acquisition');
select public.g12_refused('update atum.matrix_invocations set state=''claimed''','invocation acquisition');
select public.g12_refused('update atum_private.cloud_occurrences set state=''claimed''','occurrence acquisition');
select public.g12_refused('update atum.matrix_invocations set state=''dispatched'' where state=''claimed''','claimed invocation dispatch');
select public.g12_refused('update atum_private.cloud_occurrences set state=''dispatched'' where state=''claimed''','claimed occurrence dispatch');
select public.g12_refused('update atum_private.agent_routines set manual_run_at=clock_timestamp()','routine acquisition');

select owner,agent,generation,handover from atum_private.agent_runtime \gset
set role service_role;
select atum.agent_runtime_abort(:'owner',:'agent',:generation,:'handover');
select atum.agent_runtime_guard(:'owner',:'agent','controller',2,null);
select atum.agent_runtime_begin(:'owner',:'agent',2,'hermes','45400000-0000-4000-8000-000000000001');
reset role;
-- The successful move itself receives a queued arrival after begin.
insert into atum_private.cloud_agent_queue(owner_principal,agent_principal,source,room_id,event_id,request_hash,origin_kind,sender_device,state)
 select owner,agent,'matrix','!g12:g12.invalid','$during-final',repeat('d',64),'other','OWNER','queued' from public.g12_fixture;
select owner,agent,generation,handover from atum_private.agent_runtime \gset
select public.g12_refused(format('select atum.agent_runtime_finish(%L,%L,%s,%L,''{}'',''{}'')',:'owner',:'agent',:generation,:'handover'),'unfenced finish');
select jsonb_set(jsonb_set('{"version":1,"syncToken":null,"roomFrontiers":[],"acceptedUnanswered":[],"deliveryObligations":[],"schedules":[],"homeGeneration":0,"senderId":"stable-agent","matrixDeviceId":"DEVICE1"}'::jsonb,
 '{acceptedUnanswered}',(select jsonb_agg(jsonb_build_object('queueSeq',seq,'eventId',event_id)) from atum_private.cloud_agent_queue)),
 '{deliveryObligations}',(select jsonb_agg(jsonb_build_object('transactionId',transaction_id,'contentHash',body_sha256,'confirmedNotSent',true)) from atum_private.cloud_agent_outbox)) manifest,
 '{"drained":true,"stopped":true,"credentialsRevoked":true,"storageFenced":true}' fence \gset
select public.g12_refused(format('select atum.agent_runtime_finish(%L,%L,%s,%L,%L,%L)',:'owner',:'agent',:generation,:'handover',jsonb_set(:'manifest'::jsonb,'{acceptedUnanswered}','[]'::jsonb),:'fence'),'missing queued handover');
select public.g12_refused(format('select atum.agent_runtime_finish(%L,%L,%s,%L,%L,%L)',:'owner',:'agent',:generation,:'handover',jsonb_set(:'manifest'::jsonb,'{acceptedUnanswered}',(:'manifest'::jsonb->'acceptedUnanswered')||(:'manifest'::jsonb->'acceptedUnanswered')),:'fence'),'duplicate queue entries');
select public.g12_refused(format('select atum.agent_runtime_finish(%L,%L,%s,%L,%L,%L)',:'owner',:'agent',:generation,:'handover',jsonb_set(:'manifest'::jsonb,'{deliveryObligations,0,confirmedNotSent}','false'),:'fence'),'ambiguous send cannot import');
set role service_role;
select atum.agent_runtime_finish(:'owner',:'agent',:generation,:'handover',:'manifest',:'fence');
select atum.agent_runtime_guard(:'owner',:'agent','hermes',3,'45400000-0000-4000-8000-000000000001');
select atum.agent_runtime_read(:'owner',:'agent');
select atum.agent_runtime_snapshot(:'owner','45400000-0000-4000-8000-000000000001');
reset role;
select public.g12_refused(format('select atum.agent_runtime_finish(%L,%L,%s,%L,%L,%L)',:'owner',:'agent',:generation,:'handover',:'manifest',:'fence'),'finish exactly once');
-- Global listing must still return the untouched agent after moved-agent cleanup.
select public.g12_assert(jsonb_array_length(atum.agent_sweep_pending_publications(8))=1,'two-agent global sweep continues');
select public.g12_assert(not exists(select 1 from atum_private.agent_sweep_findings f join public.g12_fixture g on f.agent=g.agent where f.state='pending'),'moved sweep leftovers cleaned');
-- Expiry and recovery touch the other agent; neither can trip the moved-agent fence.
update atum_private.agent_sweep_findings set expires_at=clock_timestamp()-interval '1 second';
select atum.agent_sweep_pending_publications(8);
select atum_private.agent_sweep_expire_pending();
select atum_private.agent_sweep_recover_expired(agent) from public.g12_agents;
select public.g12_assert(jsonb_array_length(atum.agent_runtime_snapshot(:'owner','45400000-0000-4000-8000-000000000001'))=1,'positive eligible snapshot');
set role service_role;
select atum.agent_runtime_start('45400000-0000-4000-8000-000000000001','45400000-0000-4000-8000-000000000003',repeat('a',64),:'agent','owner',3)->>'credential' credential \gset
select atum.agent_runtime_credential_check(:'credential');
select atum.agent_runtime_start('45400000-0000-4000-8000-000000000001','45400000-0000-4000-8000-000000000003',repeat('a',64),:'agent','owner',3)->>'credential' fresh_credential \gset
select public.g12_refused(format('select atum.agent_runtime_credential_check(%L)',:'credential'),'fresh restart rejects old credential');
\set credential :fresh_credential

reset role;
set role service_role;
select public.g12_assert(jsonb_array_length(atum.agent_runtime_host_snapshot('45400000-0000-4000-8000-000000000001','45400000-0000-4000-8000-000000000003',repeat('a',64)))=1,'authenticated host positive snapshot');
reset role;
select public.g12_refused(format('select atum.agent_runtime_start(%L,%L,%L,%L,''owner'',3)','45400000-0000-4000-8000-000000000001','45400000-0000-4000-8000-000000000004',repeat('a',64),:'agent'),'stale incarnation');
update atum.principals set state='suspended' where id=:'owner';
select public.g12_refused(format('select atum.agent_runtime_credential_check(%L)',:'credential'),'suspended owner');
update atum.principals set state='active' where id=:'owner';
select public.g12_assert((select count(*)=3 from atum_private.cloud_agent_queue where state='dropped' and terminal_reason='runtime_superseded'),'queue superseded');
select public.g12_assert((select count(*)=1 from atum_private.cloud_agent_outbox where state='superseded' and published_event is null),'outbox preserved without false publication');
select public.g12_refused('update atum_private.cloud_agent_outbox set state=''published'',published_event=''$late'',published_at=clock_timestamp()','late publication');
select public.g12_refused(format('select atum.agent_runtime_guard(%L,%L,''hermes'',1,''45400000-0000-4000-8000-000000000001'')',:'owner',:'agent'),'stale host/token/Mac/start');
select public.g12_refused(format('select atum.agent_runtime_guard(%L,%L,''hermes'',3,''45400000-0000-4000-8000-000000000002'')',:'owner',:'agent'),'wrong host');
set role service_role;
select atum.agent_runtime_begin(:'owner',:'agent',3,'controller',null);
reset role;
select public.g12_assert((select desired='draining' and generation=3 from atum_private.agent_runtime),'reverse retains generation and drains');
select public.g12_refused(format('select atum.agent_runtime_start(%L,%L,%L,%L,''owner'',3)','45400000-0000-4000-8000-000000000001','45400000-0000-4000-8000-000000000003',repeat('a',64),:'agent'),'draining cannot restart');
select public.g12_assert((atum.agent_runtime_credential_renew(:'credential')->>'expires_at')::timestamptz > clock_timestamp()+interval '29 minutes','drain renewal exceeds initial 60 seconds');
select pg_sleep(61);
select atum.agent_runtime_credential_check(:'credential');
select public.g12_assert(true,'renewed bearer survives real 61-second drain');
insert into atum_private.cloud_agent_queue(owner_principal,agent_principal,source,room_id,event_id,request_hash,origin_kind,sender_device,state)
 select owner,agent,'matrix','!g12:g12.invalid','$reverse-during',repeat('e',64),'other','OWNER','queued' from public.g12_fixture;
select public.g12_refused('update atum_private.cloud_agent_queue set state=''taken'' where event_id=''$reverse-during''','drain denies new intake');
update atum_private.agent_runtime_hosts set incarnation='45400000-0000-4000-8000-000000000004';
select public.g12_refused(format('select atum.agent_runtime_credential_renew(%L)',:'credential'),'rotated host denies renewal');
update atum_private.agent_runtime_hosts set incarnation='45400000-0000-4000-8000-000000000003';
update atum_private.agent_runtime set moving_deadline=clock_timestamp()-interval '1 second';
select public.g12_refused(format('select atum.agent_runtime_credential_renew(%L)',:'credential'),'deadline denies renewal');
update atum_private.agent_runtime set moving_deadline=clock_timestamp()+interval '20 minutes';
select handover from atum_private.agent_runtime \gset
set role service_role;
select atum.agent_runtime_drained(:'owner',:'agent',3,:'handover');
select public.g12_refused(format('select atum.agent_runtime_credential_renew(%L)',:'credential'),'stopped denies renewal');
select public.g12_refused(format('select atum.agent_runtime_finish(%L,%L,3,%L,%L,%L)',:'owner',:'agent',:'handover',:'manifest',:'fence'),'reverse rejects retired queue manifest');
reset role;
select jsonb_set(jsonb_set(:'manifest'::jsonb,'{acceptedUnanswered}',
 (select jsonb_agg(jsonb_build_object('queueSeq',seq,'eventId',event_id)) from atum_private.cloud_agent_queue where state='queued')),'{deliveryObligations}','[]') manifest \gset
set role service_role;
select atum.agent_runtime_finish(:'owner',:'agent',3,:'handover',:'manifest',:'fence');
select atum.agent_runtime_guard(:'owner',:'agent','controller',4,null);
reset role;
select public.g12_assert((select count(*)=4 from atum_private.cloud_agent_queue where state='dropped' and terminal_reason='runtime_superseded'),'forward and reverse arrivals retired once');
set role service_role;
reset role;
select public.g12_refused(format('select atum.agent_runtime_credential_check(%L)',:'credential'),'issued credential stale after reverse');
update atum_private.agent_runtime_credentials set expires_at=clock_timestamp()-interval '1 second';
select public.g12_refused(format('select atum.agent_runtime_credential_check(%L)',:'credential'),'issued credential expired');
select public.g12_assert((atum.agent_runtime_read(:'owner',:'agent')->>'generation')='4','reverse epoch');
select public.g12_refused('update atum_private.cloud_agent_outbox set state=''published'',published_event=''$rollback-late'',published_at=clock_timestamp()','reverse cannot replay superseded outbox');
select public.g12_refused('update atum_private.cloud_agent_queue set state=''queued'',terminal_reason=null','reverse cannot replay superseded queue');
select public.g12_assert(not has_table_privilege('service_role','atum_private.agent_runtime','UPDATE'),'no direct service writes');
select public.g12_assert(not has_function_privilege('authenticated','atum.agent_runtime_begin(uuid,uuid,bigint,text,uuid)','EXECUTE'),'authenticated denied');
select public.g12_assert(not has_function_privilege('anon','atum.agent_runtime_read(uuid,uuid)','EXECUTE'),'anon denied');
set role authenticated;
select public.g12_refused(format('select atum.agent_runtime_read(%L,%L)',:'owner',:'agent'),'authenticated actual read');
reset role;
set role service_role;
select atum.agent_runtime_configure(:'owner',:'agent','45400000-0000-4000-8000-000000000001','45400000-0000-4000-8000-000000000003','hermes:test','/agents/g12','g12-credentials');
reset role;
\echo G12_SEEDED_SQL_OK
