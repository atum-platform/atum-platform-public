\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir fixtures/0465_hermes_chats.seed.sql
\set protected_fixture `cat services/cloud-host-bridge/tests/fixtures/media-model-selection-protected-0509.json`
create function pg_temp.media(p_media text) returns jsonb language sql as $$
 select atum.host_model_selection('46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',
 repeat('a',64),current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,1,p_media) $$;
select is(atum_private.host_media_policy()->>'policyVersion','2026-11-17.3','fallback policy version');
select is(atum_private.host_media_policy()->'protectedRouting',
 '{"image":["google-vertex/global","google-vertex/us"],"gemini":["google-vertex/global","google-vertex/us"]}'::jsonb,'both aliases confined to global/US');
select throws_ok($$select pg_temp.media('video_generate')$$,'42501','video_consent_required','unlatched video still requires consent');
select atum.video_generation_consent(current_setting('ch.owner')::uuid,'confirm','{"wordingVersion":"minimax-video-v1"}');
select is(pg_temp.media('video_generate')->>'keyPurpose','video','consented video uses separate purpose');
select is(pg_temp.media('image')#>>'{mediaPolicy,policyVersion}','2026-11-17.1','unlatched version preserved');
insert into atum_private.google_agent_latches values(current_setting('ch.agent')::uuid,current_setting('ch.owner')::uuid,'token',now(),gen_random_uuid());
select throws_ok($$select pg_temp.media('image')$$,'42501','google_route_unavailable','missing route refuses');
select throws_ok($$select pg_temp.media('video_generate')$$,'42501','media_protected_refused','latched video refuses despite consent');
select ok(atum.host_google_route('46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',repeat('a',64),
 current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,1,'hermes:test','http://127.0.0.1:18793/v1',repeat('b',64),true),'publish certified route');
-- 0511 requires ingress ON for unattested latched protected selections.
update atum_private.google_mcp_settings set enabled=true;
select is(pg_temp.media(c->'request'->>'media'),c#>'{response,data}','exact 0509 protected answer')
 from jsonb_array_elements(:'protected_fixture'::jsonb->'cases') c where c->>'status'='200';
select ok(has_function_privilege('service_role','atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint,text)','EXECUTE'),'existing service grant retained');
select ok(not has_function_privilege(r,'atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint,text)','EXECUTE'),r||' no media grant')
 from unnest(array['anon','authenticated','ledger_service','atum_drive_ingress']) r;
select ok(not has_function_privilege('service_role','atum_private.host_media_policy()','EXECUTE'),'policy stays private');
select * from finish();
rollback;
