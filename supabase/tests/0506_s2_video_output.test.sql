\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir fixtures/0465_hermes_chats.seed.sql
create function pg_temp.media(p_media text) returns jsonb language sql as $$
 select atum.host_model_selection('46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',
 repeat('a',64),current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,1,p_media) $$;
select atum.video_generation_consent(current_setting('ch.owner')::uuid,'confirm','{"wordingVersion":"minimax-video-v1"}');
select ok(not exists(select 1 from atum_private.matrix_model_catalog where alias='video-gen'),'media alias is absent from owner chat catalog');
select is(pg_temp.media('video_generate')->>'providerModel','minimax/hailuo-3-max','video generation uses trusted owner-funded route');
select is(pg_temp.media('video')->>'providerModel','google/gemini-3.8-flash','video input uses existing managed Gemini');
select is(pg_temp.media('video_generate')->'mediaModels','{"image":"image","video":"gemini","video_generate":"video-gen"}'::jsonb,'mapping survives SQL serialization');
select is(pg_temp.media('video_generate')->'outputModalities','["video"]'::jsonb,'output modalities survive');
select ok(pg_temp.media('video')->'inputModalities' @> '["video"]'::jsonb,'video capability survives');
select is(pg_temp.media('video_generate')->>'provider','openrouter','media uses managed funding');
select throws_ok($$select pg_temp.media('google/evil')$$,'P0001','runtime_invalid','caller model cannot extend policy');
select throws_ok($$select pg_temp.media('')$$,'P0001','runtime_invalid','empty intent refused');
select throws_ok($$select pg_temp.media(null)$$,'P0001','runtime_invalid','missing intent refused');
select throws_ok(format($$select atum.host_model_selection('46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',repeat('a',64),%L::uuid,%L::uuid,0,'video_generate')$$,
 current_setting('ch.owner'),current_setting('ch.agent')),'P0001','runtime_binding_invalid','stale generation refused');
-- Reuse the real latch and protected policy. Ingress OFF still requires the protected witness.
insert into atum_private.google_agent_latches values(current_setting('ch.agent')::uuid,current_setting('ch.owner')::uuid,'token',now(),gen_random_uuid());
select throws_ok($$select pg_temp.media('video_generate')$$,'42501','media_protected_refused','protected video generation refused');
select throws_ok($$select pg_temp.media('video')$$,'42501','google_route_unavailable','protected video requires witness');
select ok(not has_function_privilege('authenticated','atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint,text)','EXECUTE'),'client cannot select media');
select ok(not has_function_privilege('service_role','atum_private.host_media_policy()','EXECUTE'),'policy private');
select ok(has_function_privilege('service_role','atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint,text)','EXECUTE'),'service role can select media');
-- Isolate each remaining refusal signal in the seven-argument wrapper.
delete from atum_private.google_agent_latches where agent=current_setting('ch.agent')::uuid;
create or replace function atum.host_model_selection(p_computer uuid,p_incarnation uuid,p_digest text,
 p_owner uuid,p_agent uuid,p_generation bigint) returns jsonb language sql as $$
 select current_setting('test.media_selection')::jsonb $$;
select set_config('test.media_selection','{"provider":"openrouter","model":"gemini"}',true);
insert into atum_private.google_model_routes values(repeat('b',64),'http://127.0.0.1:18793/v1',array['atum_nguyet_thuc_zdr'],true);
insert into atum_private.agent_runtime_google_fences
 select current_setting('ch.agent')::uuid,current_setting('ch.owner')::uuid,1,
 '46500000-0000-4000-8000-000000000003'::uuid,'46500000-0000-4000-8000-000000000004'::uuid,
 'hermes:test',digest,'http://127.0.0.1:18793/v1',true,true,now()+interval '5 minutes'
 from atum_private.google_model_routes limit 1;
select throws_ok($$select pg_temp.media('video_generate')$$,'42501','media_protected_refused','runtime fence alone refuses media');
delete from atum_private.agent_runtime_google_fences where agent=current_setting('ch.agent')::uuid;
select set_config('test.media_selection','{"provider":"openrouter","model":"gemini","google_latched":true}',true);
select throws_ok($$select pg_temp.media('video_generate')$$,'42501','media_protected_refused','six-arg latched bit still refuses video output');
select set_config('test.media_selection','{"provider":"openrouter","model":"google-protected"}',true);
select throws_ok($$select pg_temp.media('video_generate')$$,'42501','media_protected_refused','six-arg protected model still refuses video output');
create or replace function atum_private.host_media_policy() returns jsonb language sql as $$ select '{}'::jsonb $$;
select set_config('test.media_selection','{"provider":"openrouter","model":"gemini"}',true);
select throws_ok($$select pg_temp.media('video_generate')$$,'P0001','media_policy_unavailable','missing video generation policy refused');
select * from finish();
rollback;
