\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir fixtures/0465_hermes_chats.seed.sql
-- 0508 requires consent before the legacy unlatched video-generation case.
select atum.video_generation_consent(current_setting('ch.owner')::uuid,'confirm','{"wordingVersion":"minimax-video-v1"}');
create function pg_temp.media(p_media text) returns jsonb language sql as $$
 select atum.host_model_selection('46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',
 repeat('a',64),current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,1,p_media) $$;
\set protected_fixture `cat services/cloud-host-bridge/tests/fixtures/media-model-selection-protected-0507.json`
select atum_private.host_media_policy()->>'policyVersion'='2026-11-17.3' as fallback_policy \gset
\if :fallback_policy
\set protected_fixture `cat services/cloud-host-bridge/tests/fixtures/media-model-selection-protected-0509.json`
\endif
-- Pin the entire legacy envelope, not just the model choice.
create temp table legacy as select m,pg_temp.media(m) answer from unnest(array['image','video','video_generate']) m;
select ok(bool_and(not(answer ?| array['protected','google_latched','providerRouting'])),'unlatched no new fields') from legacy;
select is((select answer->'mediaPolicy' from legacy limit 1),
 (atum_private.host_media_policy()-'protectedRouting')||'{"policyVersion":"2026-11-17.1"}'::jsonb,'legacy policy byte compatible');
insert into atum_private.google_agent_latches values(current_setting('ch.agent')::uuid,current_setting('ch.owner')::uuid,'token',now(),gen_random_uuid());
select throws_ok($$select pg_temp.media('image')$$,'42501','google_route_unavailable','missing certified route refuses');
select throws_ok($$select pg_temp.media('video_generate')$$,'42501','media_protected_refused','no ZDR video output');
select ok(atum.host_google_route('46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',repeat('a',64),
 current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,1,'hermes:test','http://127.0.0.1:18793/v1',repeat('b',64),true),'real certified witness published');
update atum_private.google_mcp_settings set enabled=true;
create function pg_temp.chat() returns jsonb language sql as $$
 select atum.host_model_selection('46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',
 repeat('a',64),current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,1) $$;
select is(pg_temp.media(m)->'protected','true'::jsonb,m||' protected') from unnest(array['image','video']) m;
select is(pg_temp.media(m)->'google_latched','true'::jsonb,m||' latched') from unnest(array['image','video']) m;
select is(pg_temp.media(m)->'providerRouting',(:'protected_fixture'::jsonb#>'{cases,0,response,data,providerRouting}'),m||' exact provider routing') from unnest(array['image','video']) m;
select is(pg_temp.media(m)-array['protected','google_latched','providerRouting','mediaPolicy'],answer-'mediaPolicy',m||' all legacy selection fields unchanged') from legacy where m<>'video_generate';
select is(pg_temp.media(c->'request'->>'media'),c#>'{response,data}','real SQL answer equals app fixture bytes')
 from jsonb_array_elements(:'protected_fixture'::jsonb->'cases') c where c->>'status'='200';
update atum_private.provider_connection_policy set google_data='not_allowed' where provider='atum_nguyet_thuc_zdr';
select throws_ok($$select pg_temp.media('image')$$,'42501','google_route_unavailable','same google_data predicate');
select throws_ok($$select pg_temp.chat()$$,'42501','google_route_unavailable','chat has identical revoked policy refusal');
update atum_private.provider_connection_policy set google_data='allowed' where provider='atum_nguyet_thuc_zdr';
update atum_private.google_model_routes set enabled=false;
select throws_ok($$select pg_temp.media('video')$$,'42501','google_route_unavailable','disabled certified route');
update atum_private.google_model_routes set enabled=true;
update atum_private.agent_runtime_google_fences set verified_until=now()-interval '1 second';
select is(pg_temp.chat()->>'model','google-protected','stale witness allows protected chat');
select is(pg_temp.media('image')->'protected','true'::jsonb,'stale witness allows protected media');
update atum_private.agent_runtime_google_fences set verified_until=now()+interval '5 minutes',generation=2;
select is(pg_temp.chat()->>'model','google-protected','wrong witness generation allows protected chat');
select is(pg_temp.media('video')->'protected','true'::jsonb,'wrong witness generation allows protected media');
delete from atum_private.agent_runtime_google_fences where agent=current_setting('ch.agent')::uuid;
select is(pg_temp.chat()->>'model','google-protected','missing witness allows protected chat');
select is(pg_temp.media('image')->'protected','true'::jsonb,'missing witness allows protected media');
insert into atum_private.agent_source_gates(owner,revision,gates,last_request,last_request_hash)
 values(current_setting('ch.owner')::uuid,1,
 jsonb_set(atum_private.agent_source_gate_default(),'{google}','false'::jsonb),gen_random_uuid(),repeat('a',64))
 on conflict(owner) do update set gates=jsonb_set(agent_source_gates.gates,'{google}','false'::jsonb);
select is((select gates->'google' from atum_private.agent_source_gates where owner=current_setting('ch.owner')::uuid),'false'::jsonb,'source gate is off');
select is(pg_temp.chat()->>'model','google-protected','source gate off allows protected chat');
select is(pg_temp.media('video')->'protected','true'::jsonb,'source gate off allows protected media');
select ok(not has_function_privilege('service_role','atum_private.google_protected_route_available()','EXECUTE'),'shared route predicate private');
delete from atum_private.google_agent_latches where agent=current_setting('ch.agent')::uuid;
delete from atum_private.agent_runtime_google_fences where agent=current_setting('ch.agent')::uuid;
select is(pg_temp.media(m),answer,m||' entire unlatched response unchanged') from legacy;
select ok(not has_function_privilege(r,'atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint,text)','EXECUTE'),r||' no media grant') from unnest(array['anon','authenticated','ledger_service','atum_drive_ingress']) r;
select ok(not has_function_privilege('service_role','atum_private.host_media_policy()','EXECUTE'),'private policy');
select * from finish();
rollback;
