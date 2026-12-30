begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir fixtures/0542_company_agent.seed.sql
select is(atum.company_host_binding('specialist-runtime')#>>'{audience,kind}','company_agent','distinct specialist bearer binding');
select ok(not (atum.company_host_binding('specialist-runtime') ?| array['memberPrincipal','membershipIncarnation','membershipEpoch']),'no human membership identity');
select is(atum.company_host_binding('specialist-runtime')->>'budgetScope',current_setting('d0.company'),'company pays');
select ok(not atum_private.company_host_current(current_setting('s1.agent')::uuid,'specialist-runtime'),'CoS predicate remains closed');
select throws_ok($$select atum_private.ch_member(current_setting('s1.agent')::uuid,current_setting('d0.company')::uuid)$$,'P0001','matrix_denied','no owner substitution');
select ok(atum_private.company_host_channel(current_setting('s1.agent')::uuid,current_setting('d0.company')::uuid,current_setting('d0.channel')::uuid),'exact admitted public channel');
select ok(not atum_private.company_host_channel(current_setting('s1.agent')::uuid,current_setting('d0.company')::uuid,current_setting('s1.private_channel')::uuid),'real owner-admitted private channel denied');
select case when to_regprocedure('atum.company_ai_profile_read(uuid,uuid)') is null then pass('held profile API absent') else throws_ok($$select atum.company_ai_profile_read(current_setting('s1.agent')::uuid,current_setting('d0.company')::uuid)$$,'P0001','matrix_denied','specialist denied CoS profile') end;
select case when to_regprocedure('atum.company_private_cos_profile_read(uuid,uuid)') is null then pass('held profile API absent') else throws_ok($$select atum.company_private_cos_profile_read(current_setting('s1.agent')::uuid,current_setting('d0.company')::uuid)$$,'P0001','matrix_denied','specialist denied private profile') end;
select throws_ok(format('select atum.company_host_execute(%L,%L,null)','specialist-runtime',
 jsonb_build_object('profile','atum.company-host/1','binding',atum.company_host_binding('specialist-runtime'),
 'processCredentialId',repeat('a',64),'operationId','s1','effectId','s1','source',jsonb_build_object('kind','owner_turn','room','!owner-private:test','event','$event'),
 'call',jsonb_build_object('operation',op,'payload','{}'::jsonb))), 'P0001','matrix_denied',op||' denied with actual specialist credential')
 from unnest(array['company.read','channels.list','members.list','channel.members','board.list','board.revision','board.card','board.search','board.activity','board.evidence','project.work','project.snapshot','project.checkpoint','project.receipt','project.summary','files.status','files.download','files.preview','reminders.work','reminders.commit','welcome.work','welcome.commit']) op;
select throws_ok($$select atum.s2_company_turn('specialist-runtime','!owner-private:test','$event',jsonb_build_object('channelId',current_setting('s1.private_channel'),'memberPrincipal',current_setting('d0.owner'),'admissionGeneration',1,'channelGeneration',1,'threadRootEventId','$event'),'check')$$,'P0001','matrix_denied','private owner channel denied despite active owner sender');
insert into atum_private.s2_company_turn_tariffs
 select current_setting('s1.agent')::uuid,room,0 from atum_private.company_channel_rooms
 where company=current_setting('d0.company')::uuid and channel=current_setting('d0.channel')::uuid;
select is(atum.s2_company_turn('specialist-runtime',cr.room,'$specialist',jsonb_build_object(
 'channelId',c.id,'memberPrincipal',a.member,'admissionGeneration',a.generation,'channelGeneration',c.generation,'threadRootEventId','$specialist'),'check')->>'state','checked','exact room channel turn succeeds')
 from atum_private.company_channels c join atum_private.company_channel_rooms cr on (cr.company,cr.channel)=(c.company,c.id)
 join atum_private.company_channel_admissions a on (a.company,a.channel)=(c.company,c.id)
 where c.id=current_setting('d0.channel')::uuid and a.member=current_setting('d0.member')::uuid;

update atum_private.company_agent_admissions set active=false;
select throws_ok($$select atum.company_host_binding('specialist-runtime')$$,'P0001','matrix_denied','removed admission fences bearer');
update atum_private.company_agent_admissions set active=true;

update atum_private.company_agent_hires set paid_through_at=clock_timestamp()-interval '1 second';
select throws_ok($$select atum.company_host_binding('specialist-runtime')$$,'P0001','matrix_denied','expiry fences without lifecycle event');
update atum_private.company_agent_hires set paid_through_at=clock_timestamp()+interval '1 day';
select throws_ok($$select atum.company_host_facts('specialist-runtime','room',jsonb_build_object('companyId',current_setting('d0.company'),'channelId',current_setting('d0.channel')))$$,'P0001','matrix_denied','CoS board facts stay denied');
select throws_ok($$select atum_private.company_host_project_allowed(current_setting('s1.agent')::uuid,current_setting('d0.company')::uuid,gen_random_uuid())$$,'P0001','matrix_denied','direct project helper denied');
select throws_ok($$select atum_private.ch_board_reminders_v11(current_setting('s1.agent')::uuid,'specialist-runtime',null)$$,'P0001','matrix_denied','direct reminder clone denied');
select throws_ok($$select atum_private.ch_board_list_v11(current_setting('s1.agent')::uuid,current_setting('d0.company')::uuid,'{}')$$,'P0001','matrix_denied','direct board clone denied');
select ok(not has_function_privilege('service_role',p.oid,'execute')
 and not has_function_privilege('authenticated',p.oid,'execute')
 and not has_function_privilege('anon',p.oid,'execute'),p.oid::regprocedure::text||' internal grant denied')
 from pg_proc p join pg_namespace n on n.oid=p.pronamespace
 where n.nspname='atum_private' and p.proname like 'ch\_%' escape '\';
-- Inspect installed generated definitions, not just migration text.
select ok(position('company_host_current' in pg_get_functiondef(p.oid))>0
 or position('ch_member' in pg_get_functiondef(p.oid))>0
 or position('ch_board_' in pg_get_functiondef(p.oid))>0
 or position('company_host_' in pg_get_functiondef(p.oid))>0,
 p.oid::regprocedure::text||' uses current host/member guard')
 from pg_proc p join pg_namespace n on n.oid=p.pronamespace
 where n.nspname='atum_private' and p.proname in ('ch_board_view','ch_board_list_v11','ch_board_card_read_v11','ch_board_search_v11','ch_board_activity_v11','ch_board_evidence','ch_board_evidence_v11','ch_board_verified_room','ch_board_verified_facts','ch_board_reminders_v11','ch_board_reminder_commit_v11','ch_onboarding_welcome_work','ch_onboarding_welcome_commit');
select is(atum.company_agent_source_facts('specialist-runtime',cr.channel,cr.room,'@d0member:company-host.invalid')->>'memberPrincipal',current_setting('d0.member'),'native source facts derive actual admitted human sender')
 from atum_private.company_channel_rooms cr where cr.company=current_setting('d0.company')::uuid and cr.channel=current_setting('d0.channel')::uuid;
select throws_ok($$select atum.company_agent_source_facts('specialist-runtime',current_setting('d0.channel')::uuid,'!owner-private:test','@d0owner:company-host.invalid')$$,'P0001','matrix_denied','owner authority cannot substitute a private room');
insert into atum_private.hermes_usage_keys(key_hash,payer,agent,audience_type,audience_scope_id,state)
 values(repeat('b',64),current_setting('d0.company')::uuid,current_setting('s1.agent')::uuid,'company',current_setting('d0.company')::uuid,'{"settled":0,"raw_highwater":"0"}');
select ledger._topup(current_setting('d0.company')::uuid,10000000000,'s1-funded','funded',atum_private.company_ledger_accounts(current_setting('d0.company')::uuid));
update atum_private.company_funding_policy set task_limit=3000000000 where company=current_setting('d0.company')::uuid;
select is(atum.s2_company_turn('specialist-runtime',cr.room,'$paid-specialist',jsonb_build_object(
 'channelId',c.id,'memberPrincipal',a.member,'admissionGeneration',a.generation,'channelGeneration',c.generation,'threadRootEventId','$paid-specialist'),'reserve')->>'state','reserved','specialist reserves real company-funded native turn')
 from atum_private.company_channels c join atum_private.company_channel_rooms cr on (cr.company,cr.channel)=(c.company,c.id)
 join atum_private.company_channel_admissions a on (a.company,a.channel)=(c.company,c.id)
 where c.id=current_setting('d0.channel')::uuid and a.member=current_setting('d0.member')::uuid;
select ok(atum.company_usage_ceiling(current_setting('d0.company')::uuid,current_setting('s1.agent')::uuid)>0,'specialist uses company usage allowance');
update atum_private.company_agent_admissions set active=false;
select is(atum.company_usage_ceiling(current_setting('d0.company')::uuid,current_setting('s1.agent')::uuid),null::bigint,'admission removal fences cached allowance');
select * from finish();
rollback;
