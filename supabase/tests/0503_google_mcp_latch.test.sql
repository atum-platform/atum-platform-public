\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
select ok(case when exists(select 1 from pg_roles where rolname='atum_host_bridge')
 then not has_function_privilege('atum_host_bridge',
  'atum.host_model_selection_pre_0503(uuid,uuid,text,uuid,uuid,bigint)','EXECUTE')
 else true end, 'bridge cannot execute the pre-0503 selector when provisioned');
\ir fixtures/0465_hermes_chats.seed.sql
-- Isolate the wrapper with controlled 0493 output; assembly supplies required 0493.
-- Every input branch (including fallback metadata) must survive when unlatched.
create or replace function atum.host_model_selection_pre_0503(p_computer uuid,p_incarnation uuid,p_digest text,
 p_owner uuid,p_agent uuid,p_generation bigint) returns jsonb language plpgsql as $$
begin
 perform atum.host_model_key_check(p_computer,p_incarnation,p_digest,p_owner,p_agent,p_generation);
 return current_setting('test.selection')::jsonb;
end $$;
create function pg_temp.selection() returns jsonb language sql as $$
 select atum.host_model_selection('46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',
 repeat('a',64),current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,1) $$;
create function pg_temp.publish() returns boolean language sql as $$
 select atum.host_google_route('46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',
 repeat('a',64),current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,1,
 'hermes:test','http://127.0.0.1:18793/v1',repeat('b',64),true) $$;
select set_config('test.selection',v::text,true) from (values
 ('{"provider":"openai-codex","model":"saved","effort":"high"}'::jsonb)) t(v);
select is(pg_temp.selection(),current_setting('test.selection')::jsonb, 'unlatched ChatGPT byte-compatible flag OFF');
select set_config('test.selection','{"provider":"openai-codex","model":"saved","effort":"high","chatgpt_google":{"current":true},"subscription_fallback":{"reason":"unavailable"}}',true);
select is(pg_temp.selection(),current_setting('test.selection')::jsonb,'unlatched openai-codex consent=true preserves fields');
select set_config('test.selection','{"provider":"openai-codex","model":"saved","effort":"high","chatgpt_google":{"current":false},"subscription_fallback":{"reason":"unavailable"}}',true);
select is(pg_temp.selection(),current_setting('test.selection')::jsonb,'unlatched openai-codex consent=false preserves fields');
select set_config('test.selection','{"provider":"opencode-go","model":"saved","effort":"high","chatgpt_google":{"current":true},"subscription_fallback":{"reason":"unavailable"}}',true);
select is(pg_temp.selection(),current_setting('test.selection')::jsonb,'unlatched opencode-go consent=true preserves fields');
select set_config('test.selection','{"provider":"opencode-go","model":"saved","effort":"high","chatgpt_google":{"current":false},"subscription_fallback":{"reason":"unavailable"}}',true);
select is(pg_temp.selection(),current_setting('test.selection')::jsonb,'unlatched opencode-go consent=false preserves fields');
select set_config('test.selection','{"provider":"openrouter","model":"saved","effort":"high","chatgpt_google":{"current":true},"subscription_fallback":{"reason":"unavailable"}}',true);
select is(pg_temp.selection(),current_setting('test.selection')::jsonb,'unlatched openrouter consent=true preserves fields');
select set_config('test.selection','{"provider":"openrouter","model":"saved","effort":"high","chatgpt_google":{"current":false},"subscription_fallback":{"reason":"unavailable"}}',true);
select is(pg_temp.selection(),current_setting('test.selection')::jsonb,'unlatched openrouter consent=false preserves fields');
create function pg_temp.reject_fence() returns trigger language plpgsql as $$ begin raise exception 'fence_write_failed'; end $$;
create trigger test_fence_failure before insert or update on atum_private.agent_runtime_google_fences for each row execute function pg_temp.reject_fence();
select throws_ok('select pg_temp.publish()','P0001','fence_write_failed','real fence persistence failure aborts publication');
select ok(not exists(select 1 from atum_private.agent_runtime_google_fences where agent=current_setting('ch.agent')::uuid),'failed publication leaves no latch to release against');
drop trigger test_fence_failure on atum_private.agent_runtime_google_fences;
update atum_private.google_mcp_settings set enabled=true;
select is(pg_temp.selection(),current_setting('test.selection')::jsonb,'flag ON unlatched remains byte-identical');
select ok(pg_temp.publish(),'certified transition published');
select is(pg_temp.selection()->>'provider','openrouter','latched OpenRouter selection uses certified managed model');
select is(pg_temp.selection()->'google_latched','true'::jsonb,'latched bit explicit');
select set_config('test.selection','{"provider":"openai-codex","model":"saved","effort":"high","chatgpt_google":{"current":true}}',true);
select is(pg_temp.selection()->>'model','google-protected','current consent without relay object cannot authorize subscription');
select set_config('test.selection','{"provider":"openai-codex","model":"saved","effort":"high","chatgpt_google":{"current":true},"chatgpt_relay":{"revision":2}}',true);
select is(pg_temp.selection(),current_setting('test.selection')::jsonb||'{"google_latched":true}', '0493 current exception preserves every optional field');
select set_config('test.selection','{"provider":"openai-codex","model":"saved","chatgpt_google":{"current":false}}',true);
select is(pg_temp.selection()->>'provider','openrouter','stale approval refuses subscription');
select set_config('test.selection','{"provider":"opencode-go","model":"subscription","chatgpt_google":{"current":true}}',true);
select is(pg_temp.selection()->>'provider','openrouter','ChatGPT approval cannot authorize OpenCode');
select set_config('test.selection','{"provider":"openrouter","model":"other","effort":"high","subscription_fallback":{"plan":"opencode_go","reason":"unavailable","servedBy":"nguyet-thuc"}}',true);
select is(pg_temp.selection()->>'model','google-protected','managed route overrides latched custom model');
select ok(not (pg_temp.selection() ? 'subscription_fallback'),'protected route has no subscription fallback');
select is(pg_temp.selection()->>'effort','high','owner effort preserved');
update atum_private.agent_runtime_google_fences set verified_until=now()-interval '6 minutes';
select is(pg_temp.selection()->>'model','google-protected','expired witness retains protected access');
select is(pg_temp.selection()->'google_witness_refresh','true'::jsonb,'expired witness requests refresh');
select ok(not has_function_privilege('service_role','atum.host_model_selection_pre_0503(uuid,uuid,text,uuid,uuid,bigint)','EXECUTE'),'legacy selection cannot bypass wrapper');
select ok(position('pg_advisory_xact_lock(' in pg_get_functiondef('atum.host_google_route(uuid,uuid,text,uuid,uuid,bigint,text,text,text,boolean)'::regprocedure))>0,'ingestion publication exclusive');
select ok(position('pg_advisory_xact_lock_shared(' in pg_get_functiondef('atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint)'::regprocedure))>0,'model selection shared');
update atum_private.google_mcp_settings set enabled=false;
select throws_ok('select pg_temp.selection()','42501','google_route_unavailable','flag OFF refuses existing latch');
update atum_private.google_mcp_settings set enabled=true;
delete from atum_private.agent_runtime_google_fences where agent=current_setting('ch.agent')::uuid;
insert into atum_private.google_agent_latches values(current_setting('ch.agent')::uuid,current_setting('ch.owner')::uuid,'token',now(),gen_random_uuid());
select is(pg_temp.selection()->>'model','google-protected','legacy latch alone protects route');
select is(pg_temp.selection()->'google_witness_refresh','true'::jsonb,'missing fence requests refresh');
update atum_private.provider_connection_policy set google_data='not_allowed' where provider='atum_nguyet_thuc_zdr';
select throws_ok('select pg_temp.selection()','42501','google_route_unavailable','revoked Google provider policy refuses protected routing even without a current fence');
update atum_private.provider_connection_policy set google_data='allowed' where provider='atum_nguyet_thuc_zdr';
update atum_private.google_model_routes set enabled=false;
select throws_ok('select pg_temp.selection()','42501','google_route_unavailable','no certified route refuses rather than downgrades');
update atum.principals set state='suspended' where id=current_setting('ch.owner')::uuid;
select throws_ok(format('select atum.google_mcp_prepare(%L::uuid,%L::uuid,gen_random_uuid())',
 current_setting('ch.owner'),current_setting('ch.agent')),'42501','matrix_denied','inactive owner cannot prepare Google custody');
select throws_ok(format('select atum.google_mcp_confirm(%L::uuid,%L::uuid,1)',
 current_setting('ch.owner'),current_setting('ch.agent')),'42501','matrix_denied','inactive owner cannot confirm Google custody');
select * from finish();
rollback;
