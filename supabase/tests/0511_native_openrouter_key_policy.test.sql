\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
-- Allow overlap solely in this rollback-only universal-predicate fixture.
drop index atum_private.hermes_one_spendable_key;
\ir fixtures/0465_hermes_chats.seed.sql
\set policy_fixture `cat services/gateway/tests/fixtures/native-openrouter-key-policy.json`
select set_config('test.policy_digest',(:'policy_fixture'::jsonb#>>'{attestation,digest}'),true);
create function pg_temp.eligible() returns boolean language sql as $$
 select atum_private.owner_chat_key_policy_attested(current_setting('ch.owner')::uuid) $$;
create function pg_temp.refusal() returns text language sql as $$
 select atum_private.agent_runtime_google_refusal(current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid) $$;
select ok(not pg_temp.eligible(),'no keys fails closed');
insert into atum_private.hermes_usage_keys(key_hash,payer,agent,audience_type,audience_scope_id,state)
 values(repeat('a',64),current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,'owner',current_setting('ch.owner')::uuid,'{}');
select ok(not pg_temp.eligible(),'missing attestation fails closed');
insert into atum_private.chat_key_policy_attestations(key_hash,digest,attested_at,status) values(repeat('a',64),current_setting('test.policy_digest'),clock_timestamp(),'ok');
select ok(pg_temp.eligible(),'fresh canonical policy eligible');
select is(pg_temp.refusal(),null,'native runtime needs no listener fence or route');
select ok(not atum.host_google_route('46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',repeat('a',64),current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,1,'hermes:test',null,null,false),'native host eligibility refuses ingress OFF');
insert into atum_private.google_connections(owner,revision,state,refresh_ciphertext,key_version,scopes,connected_at)
 values(current_setting('ch.owner')::uuid,1,'ready','v1.'||repeat('a',16)||'.'||repeat('b',22)||'.'||repeat('c',24),1,array[
  'openid','https://www.googleapis.com/auth/userinfo.email','https://www.googleapis.com/auth/gmail.readonly','https://www.googleapis.com/auth/gmail.send',
  'https://www.googleapis.com/auth/calendar.calendarlist.readonly','https://www.googleapis.com/auth/calendar.events','https://www.googleapis.com/auth/drive.readonly',
  'https://www.googleapis.com/auth/gmail.modify','https://www.googleapis.com/auth/calendar','https://www.googleapis.com/auth/drive',
  'https://www.googleapis.com/auth/contacts.readonly','https://www.googleapis.com/auth/spreadsheets','https://www.googleapis.com/auth/documents'],now());
select throws_ok($$select atum.agent_runtime_google_prepare(current_setting('ch.credential'))$$,'42501','google_route_unavailable','hostToken native release refuses ingress OFF');
select ok(not exists(select 1 from atum_private.google_agent_latches where agent=current_setting('ch.agent')::uuid),'refused native paths leave fresh agent unlatched');
update atum_private.google_mcp_settings set enabled=true;
select is(atum.google_mcp_prepare(current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,gen_random_uuid())->>'revision','1','native MCP prepares for fresh agent without listener fence');
select ok(exists(select 1 from atum_private.google_agent_latches where owner=current_setting('ch.owner')::uuid and agent=current_setting('ch.agent')::uuid),'MCP independently latches fresh agent before release');
select ok(atum.google_mcp_confirm(current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,1),'native MCP confirms fresh policy');
delete from atum_private.google_agent_latches where agent=current_setting('ch.agent')::uuid;
select ok(atum.host_google_route('46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',repeat('a',64),current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,1,'hermes:test',null,null,false),'native dry-run eligibility succeeds');
select ok(not exists(select 1 from atum_private.google_agent_latches where agent=current_setting('ch.agent')::uuid),'native dry-run does not latch');
select ok(atum.host_google_route('46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',repeat('a',64),current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,1,'hermes:test',null,null,true),'native publication succeeds');
select ok(exists(select 1 from atum_private.google_agent_latches where agent=current_setting('ch.agent')::uuid),'native publication latches');
delete from atum_private.google_agent_latches where agent=current_setting('ch.agent')::uuid;
select is(atum.agent_runtime_google_prepare(current_setting('ch.credential'))->>'revision','1','hostToken prepares Google content natively');
select ok(exists(select 1 from atum_private.google_agent_latches where owner=current_setting('ch.owner')::uuid and agent=current_setting('ch.agent')::uuid),'hostToken independently latches before content');
select is(atum_private.host_media_allowed('46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',repeat('a',64),current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,1),false,'hostToken latch denies video key');
select ok(not atum_private.video_funding_current(current_setting('ch.owner')::uuid),'hostToken latch denies video funding');
create or replace function atum.host_model_selection_pre_0503(p_computer uuid,p_incarnation uuid,p_digest text,
 p_owner uuid,p_agent uuid,p_generation bigint) returns jsonb language plpgsql as $$
begin
 perform atum.host_model_key_check(p_computer,p_incarnation,p_digest,p_owner,p_agent,p_generation);
 return current_setting('test.selection')::jsonb;
end $$;
create function pg_temp.selection() returns jsonb language sql as $$
 select atum.host_model_selection('46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',repeat('a',64),current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,1) $$;
create function pg_temp.media(m text) returns jsonb language sql as $$
 select atum.host_model_selection('46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',repeat('a',64),current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,1,m) $$;
select set_config('test.selection','{"provider":"openrouter","model":"sonnet"}',true);
select is(pg_temp.selection(),(:'policy_fixture'::jsonb->'nativeSelection'),'native chat equals app fixture without listener routes');
select is(pg_temp.media('image')->'native_protected','true'::jsonb,'native protected image without listener route');
select throws_ok($$select pg_temp.media('video_generate')$$,'42501','media_protected_refused','native latch refuses non-ZDR video');
select set_config('test.selection','{"provider":"openai-codex","model":"saved"}',true);
select is(pg_temp.selection(),'{"provider":"openrouter","model":"nguyet-thuc","native_protected":true,"google_latched":true,"providerRouting":{"zdr":true,"data_collection":"deny"}}'::jsonb,'native latch serves uncertified Codex on the protected route (0516)');
select set_config('test.selection','{"provider":"opencode-go","model":"saved"}',true);
select is(pg_temp.selection()->>'model','nguyet-thuc','native latch serves OpenCode on the protected route (0516)');
select set_config('test.selection','{"provider":"openai-codex","model":"saved","effort":"high","subscription_fallback":{"plan":"chatgpt"}}',true);
select is(pg_temp.selection(),'{"provider":"openrouter","model":"nguyet-thuc","effort":"high","native_protected":true,"google_latched":true,"providerRouting":{"zdr":true,"data_collection":"deny"}}'::jsonb,'protected fallback keeps effort and only native keys');
select set_config('test.selection','{"provider":"openai-codex","model":"saved","chatgpt_relay":{},"chatgpt_google":{"current":true}}',true);
select is(pg_temp.selection()->>'provider','openai-codex','certified ChatGPT relay stays the owner choice');
select set_config('test.latched_at',(select latched_at::text from atum_private.google_agent_latches where agent=current_setting('ch.agent')::uuid),true);
select pg_temp.selection();
select is((select latched_at::text from atum_private.google_agent_latches where agent=current_setting('ch.agent')::uuid),current_setting('test.latched_at'),'a selection read does not rewrite the latch');
select is(pg_temp.media('image')->'native_protected','true'::jsonb,'certified Codex owner gets native image without listeners');
select is(pg_temp.media('video')->'providerRouting','{"zdr":true,"data_collection":"deny"}'::jsonb,'certified Codex owner gets native vision without listeners');
select throws_ok($$select pg_temp.media('video_generate')$$,'42501','media_protected_refused','certified Codex latch refuses video generation');
select set_config('test.selection','{"provider":"openrouter","model":"sonnet"}',true);
update atum_private.chat_key_policy_attestations set attested_at=clock_timestamp()-interval '5 minutes';
select ok(not pg_temp.eligible(),'0607 requires a fresh canonical policy for native enrollment');
select is(pg_temp.selection()->'providerRouting','{"zdr":true,"data_collection":"deny"}'::jsonb,'stale monitor retains enrolled protected routing');
update atum_private.chat_key_policy_attestations set attested_at=clock_timestamp(),status='unknown';
select ok(not pg_temp.eligible(),'unknown closes');
update atum_private.google_mcp_settings set enabled=false;
select set_config('test.selection','{"provider":"opencode-go","model":"saved"}',true);
select is(pg_temp.selection()->'native_protected','true'::jsonb,'enrolled route survives unknown monitor: unknown latch and ingress OFF refuse OpenCode');
select set_config('test.selection','{"provider":"openrouter","model":"sonnet","subscription_fallback":{"plan":"opencode_go"}}',true);
select is(pg_temp.selection()->'native_protected','true'::jsonb,'enrolled route survives unknown monitor: unknown latch and ingress OFF refuse subscription fallback');
select set_config('test.selection','{"provider":"openai-codex","model":"saved"}',true);
select is(pg_temp.selection()->'native_protected','true'::jsonb,'enrolled route survives unknown monitor: unknown latch and ingress OFF refuse uncertified Codex');
select is(pg_temp.media('image')->'native_protected','true'::jsonb,'enrolled route survives unknown monitor: unknown latch and ingress OFF refuse protected media');
update atum_private.google_mcp_settings set enabled=true;
select set_config('test.selection','{"provider":"openrouter","model":"sonnet"}',true);
update atum_private.chat_key_policy_attestations set status='violated';
select ok(not pg_temp.eligible(),'violated closes');
update atum_private.chat_key_policy_attestations set status='ok',digest=repeat('b',64);
select ok(not pg_temp.eligible(),'other policy revision closes');
update atum_private.chat_key_policy_attestations set digest=current_setting('test.policy_digest'),attested_at=clock_timestamp()+interval '1 minute';
select ok(not pg_temp.eligible(),'future attestation closes');
update atum_private.chat_key_policy_attestations set attested_at=clock_timestamp();
-- Explicitly exercise the universal predicate with overlapping predecessor keys.
insert into atum_private.hermes_usage_keys(key_hash,payer,agent,audience_type,audience_scope_id,state)
 values(repeat('b',64),current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,'owner',current_setting('ch.owner')::uuid,'{}');
select ok(not pg_temp.eligible(),'one unattested predecessor closes all owner agents');
insert into atum_private.chat_key_policy_attestations(key_hash,digest,attested_at,status) values(repeat('b',64),current_setting('test.policy_digest'),clock_timestamp(),'ok');
select ok(pg_temp.eligible(),'every nonfinal key fresh and ok');
update atum_private.hermes_usage_keys set state='{"final":true}' where key_hash=repeat('b',64);
update atum_private.chat_key_policy_attestations set status='unknown' where key_hash=repeat('b',64);
select ok(pg_temp.eligible(),'final predecessor excluded');
insert into atum_private.hermes_usage_keys(key_hash,payer,agent,audience_type,audience_scope_id,state,purpose)
 values(repeat('c',64),current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,'owner',current_setting('ch.owner')::uuid,'{}','video');
select ok(pg_temp.eligible(),'video policy excluded');
update atum_private.chat_key_policy_attestations set status='unknown';
insert into atum_private.google_model_routes values(repeat('d',64),'http://127.0.0.1:18793/v1',array['test_protected'],true);
insert into atum_private.provider_connection_policy values('test_protected','allowed','allowed','synthetic',current_date);
insert into atum_private.agent_runtime_google_fences
 select agent,owner,generation,computer,incarnation,image,repeat('d',64),'http://127.0.0.1:18793/v1',true,true,clock_timestamp()+interval '5 minutes'
 from atum_private.agent_runtime where agent=current_setting('ch.agent')::uuid;
select is(pg_temp.refusal(),'not_eligible','assigned native policy failure cannot use legacy witness');
insert into atum_private.google_model_routes values(repeat('e',64),'http://127.0.0.1:18794/v1',array['atum_nguyet_thuc_zdr'],true);
select is(pg_temp.selection()->'native_protected','true'::jsonb,'unknown monitor retains assigned native route without legacy downgrade');
update atum_private.google_agent_latches set native_protected=false;
select is(pg_temp.refusal(),null,'never-assigned legacy witness remains an alternative');
select is(pg_temp.selection()->>'model','google-protected','never-assigned owner retains legacy protected selection');
select ok(not has_table_privilege(r,'atum_private.chat_key_policy_attestations','INSERT,UPDATE,DELETE'),r||' cannot attest') from unnest(array['anon','authenticated','service_role']) r;
select ok(not has_function_privilege('authenticated','atum_private.owner_chat_key_policy_attested(uuid)','EXECUTE'),'client cannot call private predicate');
select * from finish();
rollback;
