-- Real auxiliary organization rows exercise personal RPC entry points. Every
-- attempt is retried after a savepoint rollback, and the outer fixture rolls back.
begin;
select no_plan();
insert into atum.principals(id,kind) values
 ('44900000-0000-4000-8000-000000000051','organization'),
 ('44900000-0000-4000-8000-000000000052','agent');
select set_config('o2.org','44900000-0000-4000-8000-000000000051',true);
select set_config('o2.agent','44900000-0000-4000-8000-000000000052',true);
select set_config('o2.human',(atum.matrix_resolve_principal('https://o2-routes.test','human')->>'principal'),true);
select atum.matrix_assign_agent(current_setting('o2.human')::uuid,'https://o2-routes.test','human-agent','@human-agent:o2-routes.test');
insert into atum_private.owner_time_zones(owner,zone) values(current_setting('o2.org')::uuid,'Asia/Ho_Chi_Minh');
update atum_private.agent_routine_seed_settings set enabled=true where agent is null;
insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user,answering_mode)
values(current_setting('o2.org')::uuid,current_setting('o2.agent')::uuid,'https://o2-routes.test','org-agent','@org-agent:o2-routes.test','local');
-- Explicit shared assistant, as opposed to the personal default trigger.
insert into atum.assistants(owner_principal,principal,identity_id,display_name,is_default)
values(current_setting('o2.org')::uuid,current_setting('o2.agent')::uuid,gen_random_uuid(),'Company fixture',true);
insert into atum_private.cloud_controllers(id,capacity) values('44900000-0000-4000-8000-000000000053',1000);
insert into atum_private.cloud_controller_credentials(controller,digest)
values('44900000-0000-4000-8000-000000000053',repeat('a',64));
-- More hidden rows than a page, followed by a supported human tombstone.
create temp table o2_executors as select gen_random_uuid() id,n from generate_series(1,102) n;
insert into atum.matrix_executors(id,owner,agent,device,operation_id,state,kind)
select id,case when n=102 then current_setting('o2.human')::uuid else current_setting('o2.org')::uuid end,
null,'O2-'||id,gen_random_uuid(),'active','owner_reader' from o2_executors;
insert into atum_private.cloud_enrollments(owner,kind,executor,controller,request_id,request_hash,disclosure_version,state)
select case when n=102 then current_setting('o2.human')::uuid else current_setting('o2.org')::uuid end,
'owner_reader',id,'44900000-0000-4000-8000-000000000053',gen_random_uuid(),repeat('b',64),1,'revoked'
from o2_executors order by n;
select set_config('o2.executor',(select id::text from o2_executors where n=1),true);
-- A cloud-shaped org enrollment with a lifecycle row is database-valid.
update atum.matrix_executors set agent=current_setting('o2.agent')::uuid,kind='cloud' where id=current_setting('o2.executor')::uuid;
update atum_private.cloud_enrollments set kind='cloud',agent=current_setting('o2.agent')::uuid,state='active' where executor=current_setting('o2.executor')::uuid;
insert into atum_private.mobile_agent_lifecycle_requests(owner,request,input_hash,display_name,owner_device,disclosure_version,agent,assistant,enrollment)
select current_setting('o2.org')::uuid,gen_random_uuid(),repeat('b',64),'Company fixture','O2',1,current_setting('o2.agent')::uuid,s.id,e.id
from atum.assistants s join atum_private.cloud_enrollments e on e.executor=current_setting('o2.executor')::uuid where s.principal=current_setting('o2.agent')::uuid;
insert into atum_private.agent_sweep_state(agent,owner,assistant,next_due_at,warmup_anchor_at,warmup_next_index,warmup_next_due_at)
select principal,owner_principal,id,clock_timestamp(),clock_timestamp(),1,'2099-01-01'::timestamptz from atum.assistants where principal=current_setting('o2.agent')::uuid;
create temp table o2_legacy_sweep as select to_jsonb(s) snapshot from atum_private.agent_sweep_state s where agent=current_setting('o2.agent')::uuid;
insert into atum_private.matrix_model_daily_notices(owner,agent,day,kind,notice_key,state,claim_token,claimed_at)
values(current_setting('o2.org')::uuid,current_setting('o2.agent')::uuid,current_date,'eighty_percent',
'daily-cap-notice:44900000-0000-4000-8000-000000000052:'||current_date||':eighty_percent','claimed','44900000-0000-4000-8000-000000000054',clock_timestamp());
insert into atum_private.matrix_model_destination_state(owner,agent,revision,daily_protons) values(current_setting('o2.org')::uuid,current_setting('o2.agent')::uuid,1,200000);
create temp table o2_notice as select to_jsonb(n) snapshot from atum_private.matrix_model_daily_notices n where owner=current_setting('o2.org')::uuid;
savepoint retry;

select is(jsonb_array_length(atum.cloud_controller_assignments('44900000-0000-4000-8000-000000000053',repeat('a',64),null)->'assignments'),1,'hidden organizations do not starve a page with a human tombstone');
select is(atum.cloud_controller_assignments('44900000-0000-4000-8000-000000000053',repeat('a',64),null)->>'cursor','c'||(select change_id from atum_private.cloud_enrollments where owner=current_setting('o2.human')::uuid),'cursor advances over hidden rows to supported personal tombstone');
select throws_ok($$select atum.cloud_controller_mas_binding('44900000-0000-4000-8000-000000000053',current_setting('o2.executor')::uuid,repeat('a',64))$$,'P0001','matrix_denied','organization personal MAS binding denied');
select is(atum.matrix_agent_profiles(current_setting('o2.org')::uuid,current_setting('o2.agent')::uuid,'{"operation":"list"}')->>'error','denied','organization personal profile list denied');
select throws_ok($$select atum.cloud_controller_agent_lifecycle_room('44900000-0000-4000-8000-000000000053',current_setting('o2.executor')::uuid,repeat('a',64),'!o2:o2.test')$$,'P0001','matrix_denied','organization lifecycle room denied before mutation');
select is((select room_id from atum_private.mobile_agent_lifecycle_requests where owner=current_setting('o2.org')::uuid),null::text,'no lifecycle room residue');
select throws_ok($$select atum.matrix_model_daily_notice(current_setting('o2.org')::uuid,current_setting('o2.agent')::uuid,'{"operation":"claim","claimToken":"44900000-0000-4000-8000-000000000054"}')$$,'42501','matrix_denied','organization notice claim denied');
select throws_ok(format('select atum.matrix_model_daily_notice(%L::uuid,%L::uuid,%L::jsonb)',current_setting('o2.org'),current_setting('o2.agent'),jsonb_build_object('operation','published','claimToken','44900000-0000-4000-8000-000000000054','noticeKey','daily-cap-notice:44900000-0000-4000-8000-000000000052:'||current_date||':eighty_percent','publishedEvent','$o2:o2.test')),'42501','matrix_denied','organization notice publication denied');
select is((select to_jsonb(n) from atum_private.matrix_model_daily_notices n where owner=current_setting('o2.org')::uuid),(select snapshot from o2_notice),'legacy notice untouched');
update atum_private.owner_time_zones set zone='UTC' where owner=current_setting('o2.org')::uuid;
select is((select to_jsonb(s) from atum_private.agent_sweep_state s where agent=current_setting('o2.agent')::uuid),(select snapshot from o2_legacy_sweep),'legacy organization warmup never rescheduled');
select is((atum.admin_report_assistants(1)->'assistants'->>'total')::bigint,(select count(*) from atum.assistants a join atum.principals p on p.id=a.owner_principal and p.kind='human'),'people report counts only human-owned assistants');
select is((atum.admin_report_assistants(1)->'cloud'->>'seats_used')::bigint,(select count(*) from atum_private.cloud_enrollments e join atum.principals p on p.id=e.owner and p.kind='human' where e.state not in ('revoking','revoked')), 'people report excludes organization cloud enrollments');
rollback to retry;

select is(jsonb_array_length(atum.cloud_controller_assignments('44900000-0000-4000-8000-000000000053',repeat('a',64),null)->'assignments'),1,'hidden organizations do not starve a page with a human tombstone');
select is(atum.cloud_controller_assignments('44900000-0000-4000-8000-000000000053',repeat('a',64),null)->>'cursor','c'||(select change_id from atum_private.cloud_enrollments where owner=current_setting('o2.human')::uuid),'cursor advances over hidden rows to supported personal tombstone');
select throws_ok($$select atum.cloud_controller_mas_binding('44900000-0000-4000-8000-000000000053',current_setting('o2.executor')::uuid,repeat('a',64))$$,'P0001','matrix_denied','organization personal MAS binding denied');
select is(atum.matrix_agent_profiles(current_setting('o2.org')::uuid,current_setting('o2.agent')::uuid,'{"operation":"list"}')->>'error','denied','organization personal profile list denied');
select throws_ok($$select atum.cloud_controller_agent_lifecycle_room('44900000-0000-4000-8000-000000000053',current_setting('o2.executor')::uuid,repeat('a',64),'!o2:o2.test')$$,'P0001','matrix_denied','organization lifecycle room denied before mutation');
select is((select room_id from atum_private.mobile_agent_lifecycle_requests where owner=current_setting('o2.org')::uuid),null::text,'no lifecycle room residue');
select throws_ok($$select atum.matrix_model_daily_notice(current_setting('o2.org')::uuid,current_setting('o2.agent')::uuid,'{"operation":"claim","claimToken":"44900000-0000-4000-8000-000000000054"}')$$,'42501','matrix_denied','organization notice claim denied');
select throws_ok(format('select atum.matrix_model_daily_notice(%L::uuid,%L::uuid,%L::jsonb)',current_setting('o2.org'),current_setting('o2.agent'),jsonb_build_object('operation','published','claimToken','44900000-0000-4000-8000-000000000054','noticeKey','daily-cap-notice:44900000-0000-4000-8000-000000000052:'||current_date||':eighty_percent','publishedEvent','$o2:o2.test')),'42501','matrix_denied','organization notice publication denied');
select is((select to_jsonb(n) from atum_private.matrix_model_daily_notices n where owner=current_setting('o2.org')::uuid),(select snapshot from o2_notice),'legacy notice untouched');
update atum_private.owner_time_zones set zone='UTC' where owner=current_setting('o2.org')::uuid;
select is((select to_jsonb(s) from atum_private.agent_sweep_state s where agent=current_setting('o2.agent')::uuid),(select snapshot from o2_legacy_sweep),'legacy organization warmup never rescheduled');
select is((atum.admin_report_assistants(1)->'assistants'->>'total')::bigint,(select count(*) from atum.assistants a join atum.principals p on p.id=a.owner_principal and p.kind='human'),'people report counts only human-owned assistants');
select is((atum.admin_report_assistants(1)->'cloud'->>'seats_used')::bigint,(select count(*) from atum_private.cloud_enrollments e join atum.principals p on p.id=e.owner and p.kind='human' where e.state not in ('revoking','revoked')), 'people report excludes organization cloud enrollments');

-- Remove only intentionally imported legacy fixtures, then prove producers left
-- no personal state. The outer rollback removes all identities and enrollments.
delete from atum_private.agent_sweep_state where owner=current_setting('o2.org')::uuid;
delete from atum_private.matrix_model_daily_notices where owner=current_setting('o2.org')::uuid;
select is((select count(*) from atum.assistants where principal=current_setting('o2.agent')::uuid and owner_user_id is not null),0::bigint,'company has no human auth association');
select is((select count(*) from atum_private.agent_routine_seeds where agent=current_setting('o2.agent')::uuid),0::bigint,'zero personal routine receipts');
select is((select count(*) from atum_private.agent_routines where agent=current_setting('o2.agent')::uuid),0::bigint,'zero personal routines');
select is((select count(*) from atum_private.agent_jobs where agent=current_setting('o2.agent')::uuid),0::bigint,'zero personal job arms');
select is((select count(*) from atum_private.agent_sweep_state where owner=current_setting('o2.org')::uuid),0::bigint,'zero new sweeps or warmups');
select is((select count(*) from atum_private.account_preferences where owner_principal=current_setting('o2.org')::uuid),0::bigint,'zero personal pet preferences');
select is((select count(*) from atum_private.matrix_execution_policies where owner=current_setting('o2.org')::uuid),0::bigint,'zero personal policies');
select is((select count(*) from atum_private.agent_hire_seats where owner=current_setting('o2.org')::uuid),0::bigint,'zero personal seats');
delete from atum_private.matrix_model_destination_state where owner=current_setting('o2.org')::uuid;
select is((select count(*) from atum_private.matrix_pet_visits where owner=current_setting('o2.org')::uuid),0::bigint,'zero personal pet visits');
select is((select count(*) from atum_private.matrix_model_daily_notices where owner=current_setting('o2.org')::uuid),0::bigint,'zero new personal notices');
select * from finish();
rollback;
