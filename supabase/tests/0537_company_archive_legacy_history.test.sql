\set ON_ERROR_STOP on
begin;
set local search_path=public,extensions;
select no_plan();
\ir fixtures/0467_company_host.seed.sql
delete from atum_private.agent_runtime_credentials where agent=current_setting('d0.agent')::uuid;
delete from atum_private.agent_runtime where agent=current_setting('d0.agent')::uuid;
do $$ declare i integer; q bigint; f uuid; t uuid; begin
for i in 1..5 loop
f:=gen_random_uuid();t:=gen_random_uuid();
insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,fence,state,expires_at)
select '!archive:invalid','$archive'||i,agent,company,executor,repeat('a',64),'sender','agent',f,'completed',clock_timestamp()-interval '1 day' from atum_private.company_ai_agents where agent=current_setting('d0.agent')::uuid;
insert into atum_private.cloud_agent_queue(owner_principal,agent_principal,source,room_id,event_id,request_hash,origin_kind,state,terminal_reason,sender_device)
values(current_setting('d0.company')::uuid,current_setting('d0.agent')::uuid,'matrix','!archive:invalid','$archive'||i,repeat('a',64),'other','done','completed','sender') returning seq into q;
insert into atum_private.company_ai_runs(task,request_id,verified_hash,company,requester,requester_membership_epoch,channel,channel_admission_generation,thread_root,trigger_event,agent,assignment_epoch,queue_seq,invocation_fence,authority_generation,channel_generation,source_generation,publication_scope_digest,state)
values(t,gen_random_uuid(),repeat('a',64),current_setting('d0.company')::uuid,current_setting('d0.owner')::uuid,1,current_setting('d0.channel')::uuid,1,'$archive'||i,'$archive'||i,current_setting('d0.agent')::uuid,1,q,f,1,1,0,repeat('a',64),'published');
insert into atum_private.cloud_agent_outbox(outbox_id,owner_principal,agent_principal,queue_seq,invocation_id,kind,body_sha256,body_key,transaction_id,lease_generation,state,published_event,published_at)
values(gen_random_uuid(),current_setting('d0.company')::uuid,current_setting('d0.agent')::uuid,q,f,'answer',repeat('a',64),'archive/body/'||i,gen_random_uuid(),1,'published','$answer'||i,clock_timestamp());
end loop;end $$;
insert into atum_private.cloud_agent_home(agent_principal,owner_principal,generation,manifest_key,manifest_sha256,size_bytes,image_digest,config_digest,quiesced,parent_generation,committed_lease_generation)
values(current_setting('d0.agent')::uuid,current_setting('d0.company')::uuid,3,'archive/manifest',repeat('a',64),0,'sha256:'||repeat('b',64),'sha256:'||repeat('c',64),true,2,1);
insert into atum_private.cloud_agent_home_history select agent_principal,owner_principal,i,'archive/'||i,manifest_sha256,size_bytes,image_digest,config_digest,quiesced,i-1,committed_lease_generation,null,committed_at from atum_private.cloud_agent_home cross join generate_series(1,3)i where agent_principal=current_setting('d0.agent')::uuid;
insert into atum_private.agent_home_placements(home_id,owner_principal,agent_principal,location_kind,home_epoch,placement_revision,selected_generation,rollback_floor_generation)
values(gen_random_uuid(),current_setting('d0.company')::uuid,current_setting('d0.agent')::uuid,'cloud',1,1,3,1);
create temp table before_rows as
select 'atum_private.company_ai_runs'::text source_table,to_jsonb(r) row_data from atum_private.company_ai_runs r where agent=current_setting('d0.agent')::uuid
union all select 'atum.matrix_invocations',to_jsonb(r) from atum.matrix_invocations r where agent=current_setting('d0.agent')::uuid
union all select 'atum_private.cloud_agent_queue',to_jsonb(r) from atum_private.cloud_agent_queue r where agent_principal=current_setting('d0.agent')::uuid
union all select 'atum_private.cloud_agent_outbox',to_jsonb(r) from atum_private.cloud_agent_outbox r where agent_principal=current_setting('d0.agent')::uuid
union all select 'atum_private.cloud_agent_home',to_jsonb(r) from atum_private.cloud_agent_home r where agent_principal=current_setting('d0.agent')::uuid
union all select 'atum_private.cloud_agent_home_history',to_jsonb(r) from atum_private.cloud_agent_home_history r where agent_principal=current_setting('d0.agent')::uuid
union all select 'atum_private.agent_home_placements',to_jsonb(r) from atum_private.agent_home_placements r where agent_principal=current_setting('d0.agent')::uuid;
insert into atum_private.company_ai_leases(executor,assignment_epoch,home_epoch,holder,token,generation,acquired_at,expires_at)
select executor,1,1,gen_random_uuid(),repeat('t',32),1,clock_timestamp(),clock_timestamp()+interval '90 seconds'
from atum_private.company_ai_agents where agent=current_setting('d0.agent')::uuid;
select throws_ok($$select atum.company_archive_legacy_history(current_setting('d0.company')::uuid,current_setting('d0.agent')::uuid,current_setting('d0.owner')::uuid)$$,'P0001','company_fresh_busy','live lease refuses with history present');
select is((select count(*) from atum_private.company_legacy_archive),0::bigint,'busy refusal copied nothing');
update atum_private.company_ai_leases set acquired_at=clock_timestamp()-interval '2 minutes',expires_at=clock_timestamp()-interval '1 minute' where executor=(select executor from atum_private.company_ai_agents where agent=current_setting('d0.agent')::uuid);
select throws_ok($$select atum.company_archive_legacy_history(current_setting('d0.company')::uuid,current_setting('d0.agent')::uuid,current_setting('d0.member')::uuid)$$,'P0001','company_archive_denied','member cannot archive');
update atum_private.company_ai_runs set state='queued' where agent=current_setting('d0.agent')::uuid;
select throws_ok($$select atum.company_archive_legacy_history(current_setting('d0.company')::uuid,current_setting('d0.agent')::uuid,current_setting('d0.owner')::uuid)$$,'P0001','company_archive_pending_work','pending obligations cannot be discarded');
update atum_private.company_ai_runs set state='published' where agent=current_setting('d0.agent')::uuid;
create temp table original as select atum.company_archive_legacy_history(current_setting('d0.company')::uuid,current_setting('d0.agent')::uuid,current_setting('d0.owner')::uuid) receipt;
select is((select receipt->>'archivedNow' from original),'25','exact prod-shaped 25 rows archived');
select is((select receipt->'counts' from original),'{"atum.matrix_invocations":5,"atum_private.company_ai_runs":5,"atum_private.cloud_agent_home":1,"atum_private.cloud_agent_queue":5,"atum_private.cloud_agent_outbox":5,"atum_private.agent_home_placements":1,"atum_private.cloud_agent_home_history":3}'::jsonb,'exact per-table counts');
select is(atum.company_runtime_fresh_check(current_setting('d0.company')::uuid,current_setting('d0.agent')::uuid),'{"fresh":true}'::jsonb,'fresh passes');
create temp table retry as select atum.company_archive_legacy_history(current_setting('d0.company')::uuid,current_setting('d0.agent')::uuid,current_setting('d0.owner')::uuid) receipt;
select is((select receipt->>'archivedNow' from retry),'0','retry no-op');
select is((select receipt->>'sha256' from retry),(select receipt->>'sha256' from original),'digest stable across retry');
select is((select count(*) from atum_private.company_legacy_archive),25::bigint,'no duplicated archive rows');
select is(jsonb_array_length(atum.company_archived_legacy_turns(current_setting('d0.company')::uuid,current_setting('d0.agent')::uuid,current_setting('d0.owner')::uuid)),5,'five archived Q&A references');
select throws_ok($$delete from atum_private.company_legacy_archive$$,'P0001','company_archive_append_only','archive deletion refused');
select throws_ok($$truncate atum_private.company_legacy_archive$$,'P0001','company_archive_append_only','archive truncation refused');
select ok(not has_function_privilege('authenticated','atum.company_archive_legacy_history(uuid,uuid,uuid)','execute'),'operator only');
select ok(not exists(select * from before_rows except select source_table,row_data from atum_private.company_legacy_archive),'all original row bytes preserved');
select throws_ok($$update atum_private.company_legacy_archive set row_data='{}'$$,'P0001','company_archive_append_only','archive update refused');
select * from finish();
rollback;
