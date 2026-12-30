\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir fixtures/0465_hermes_chats.seed.sql
create function pg_temp.consent(action text,input jsonb default '{}'::jsonb) returns jsonb language sql as $$
 select atum.video_generation_consent(current_setting('ch.owner')::uuid,action,input) $$;
create function pg_temp.media() returns jsonb language sql as $$
 select atum.host_model_selection('46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',repeat('a',64),current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,1,'video_generate') $$;
select is(pg_temp.consent('read')->>'current','false','empty consent');
select throws_ok('select pg_temp.media()','42501','video_consent_required','consent required');
select throws_ok($$select pg_temp.consent('confirm','{"wordingVersion":"old"}')$$,'PT409','video_consent_conflict','unknown wording');
select is(pg_temp.consent('confirm','{"wordingVersion":"minimax-video-v1"}')->>'revision','1','first confirm');
select is(pg_temp.consent('confirm','{"wordingVersion":"minimax-video-v1"}')->>'revision','1','repeat confirm is read');
select is(pg_temp.consent('read')->>'current','true','current read');
select is(pg_temp.media()->>'keyPurpose','video','video key purpose');
\set video_key_fixture `cat services/cloud-host-bridge/tests/fixtures/video-consent-0507.json`
\set video_0506_fixture `cat services/cloud-host-bridge/tests/fixtures/media-model-selection-video-generate-0506.json`
select is(pg_temp.media(),:'video_key_fixture'::jsonb#>'{cases,0,response,data}','real SQL equals pinned video-key fixture');
select is(pg_temp.media()-'keyPurpose',:'video_0506_fixture'::jsonb#>'{cases,0,response,data}','0506 envelope retains exact bytes plus key purpose');

select ok(atum_private.video_funding_current(current_setting('ch.owner')::uuid),'fresh demand funds with current consent');
update atum_private.video_generation_demand set requested_at=clock_timestamp()-interval '31 minutes';
select ok(not atum_private.video_funding_current(current_setting('ch.owner')::uuid),'expired demand defunds');
select pg_temp.media();
select is(pg_temp.consent('revoke','{"requestId":"50700000-0000-4000-8000-000000000001"}')->>'revision','2','revoke');
select is(pg_temp.consent('read')->>'current','false','revoked read');
select ok(not atum_private.video_funding_current(current_setting('ch.owner')::uuid),'revoke defunds');
select throws_ok('select pg_temp.media()','42501','video_consent_required','revoked selection');
select is(pg_temp.consent('confirm','{"wordingVersion":"minimax-video-v1"}')->>'revision','3','reconfirm');
select ok(not atum_private.video_funding_current(current_setting('ch.owner')::uuid),'reconfirm still needs fresh demand');
select pg_temp.media();
select ok(atum_private.video_funding_current(current_setting('ch.owner')::uuid),'reconfirm and demand restores funding');
select is(pg_temp.consent('revoke','{"requestId":"50700000-0000-4000-8000-000000000001"}')->>'revision','2','original revoke receipt after reconfirm');
select is(pg_temp.consent('read')->>'current','true','replayed revoke cannot revoke reconfirm');
select pg_temp.consent('revoke','{"requestId":"50700000-0000-4000-8000-000000000002"}');
insert into atum_private.google_agent_latches values(current_setting('ch.agent')::uuid,current_setting('ch.owner')::uuid,'token',now(),gen_random_uuid());
select throws_ok('select pg_temp.media()','42501','media_protected_refused','protected refusal precedes consent');
select ok(not has_function_privilege('authenticated','atum.video_generation_consent(uuid,text,jsonb)','execute'),'no client RPC');
select ok(not has_function_privilege('anon','atum_private.video_consent_current(uuid)','execute'),'no client eligibility');
select ok(not has_table_privilege('authenticated','atum_private.video_generation_consents','select,insert,update,delete'),'no client columns');
select ok(not has_table_privilege('anon','atum_private.video_generation_revoke_receipts','select,insert,update,delete'),'no client receipts');
select matches(pg_get_indexdef('atum_private.hermes_one_spendable_key'::regclass),'UNIQUE.*payer, purpose.*final','one nonfinal key per purpose');
select is((select column_default from information_schema.columns where table_schema='atum_private' and table_name='hermes_usage_keys' and column_name='purpose'),'''chat''::text','existing keys default chat');
insert into atum_private.hermes_usage_keys(key_hash,payer,agent,audience_type,audience_scope_id,state)
values(repeat('c',64),current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,'owner',current_setting('ch.owner')::uuid,'{}');
select lives_ok($$insert into atum_private.hermes_usage_keys(key_hash,payer,agent,audience_type,audience_scope_id,state,purpose)
values(repeat('d',64),current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,'owner',current_setting('ch.owner')::uuid,'{}','video')$$,'second purpose allowed');
select throws_ok($$insert into atum_private.hermes_usage_keys(key_hash,payer,agent,audience_type,audience_scope_id,state,purpose)
values(repeat('e',64),current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,'owner',current_setting('ch.owner')::uuid,'{}','video')$$,
'23505',null,'duplicate video key refused');
select throws_ok($$insert into atum_private.hermes_usage_keys(key_hash,payer,agent,audience_type,audience_scope_id,state)
values(repeat('e',64),current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,'owner',current_setting('ch.owner')::uuid,'{}')$$,
'23505',null,'duplicate chat key refused');
select matches(pg_get_functiondef('atum.host_owner_notice(uuid,uuid,text,uuid,uuid,text)'::regprocedure),'purpose=''chat''','owner notice remains chat scoped');
select matches(pg_get_functiondef('atum.agent_runtime_signup_finish(uuid,uuid,uuid)'::regprocedure),'k.purpose=''chat''','signup requires chat custody');
select pg_temp.consent('confirm','{"wordingVersion":"minimax-video-v1"}');
select is(atum_private.host_media_allowed('46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',repeat('a',64),current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,1),false,'current consent cannot bypass latch at key pull');
select ok(not atum_private.video_funding_current(current_setting('ch.owner')::uuid),'latched agent cannot fund');
select matches(pg_get_functiondef('atum_private.hermes_due_seats(text)'::regprocedure),'k.purpose=''chat''','video cannot claim due seats');
select matches(pg_get_functiondef('atum_private.hermes_renew_seat(text,uuid,integer,bigint)'::regprocedure),'k.purpose=''chat''','video cannot renew seats');
select matches(pg_get_functiondef('atum_private.hermes_runtime_finish_guard()'::regprocedure),'purpose=''chat''','video does not pin enrollment agent');
select * from finish();
rollback;
