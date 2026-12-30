\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

insert into atum.principals(id,kind,state) values
  ('53900000-0000-4000-8000-000000000001','human','active'),
  ('53900000-0000-4000-8000-000000000002','human','active'),
  ('53900000-0000-4000-8000-000000000003','agent','active');

insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,identity_key_spki,identity_key_id,
  approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state)
select d,o,'Test Mac','15.0',k,atum_private.key_id(k),k,atum_private.key_id(k),'@test:example.test',d::text,repeat('a',43),1,
  array['terminal'],array['fixture'],'active'
from (values
  ('53900000-0000-4000-8000-000000000011'::uuid,'53900000-0000-4000-8000-000000000001'::uuid,
    atum_private.p256_spki('MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEn7MS_Ta1NcBesRiLAERvMa8mF_C4HIXDTWMQNKoAG53QotMH0l6fM9PMoM3sLL9Fss8ZWenswDiW5Fod98NpNg')),
  ('53900000-0000-4000-8000-000000000012'::uuid,'53900000-0000-4000-8000-000000000002'::uuid,
    atum_private.p256_spki('MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEzQA1jzcQW-YCPTcj-Z8_Jl0nUInMgICzWUqAudHJQ70kwSRyJu8CrB760jBeO10g_h2M4NNBV3kr-Km2RkhBtQ'))
) v(d,o,k);
insert into atum_private.work_routes(device_service_id,enrollment_epoch)
  values ('53900000-0000-4000-8000-000000000011',1), ('53900000-0000-4000-8000-000000000012',1);

insert into atum_private.google_connections(owner,revision,state,refresh_ciphertext,key_version,scopes,connected_at)
values ('53900000-0000-4000-8000-000000000001',1,'ready','v1.'||repeat('a',16)||'.'||repeat('b',22)||'.'||repeat('c',32),
  1,array[
  'openid','https://www.googleapis.com/auth/userinfo.email','https://www.googleapis.com/auth/gmail.readonly',
  'https://www.googleapis.com/auth/gmail.send','https://www.googleapis.com/auth/calendar.calendarlist.readonly',
  'https://www.googleapis.com/auth/calendar.events','https://www.googleapis.com/auth/drive.readonly',
  'https://www.googleapis.com/auth/gmail.modify','https://www.googleapis.com/auth/calendar','https://www.googleapis.com/auth/drive',
  'https://www.googleapis.com/auth/contacts.readonly','https://www.googleapis.com/auth/spreadsheets','https://www.googleapis.com/auth/documents'],now());
insert into atum_private.provider_connections(owner,provider,revision,state,secret_ciphertext,key_version,connected_at)
values ('53900000-0000-4000-8000-000000000001','opencode_go',1,'connected',
  'v1.'||repeat('d',16)||'.'||repeat('e',22)||'.'||repeat('f',32),1,now());
insert into atum_private.account_tool_connections(owner,name,url,state) values
  ('53900000-0000-4000-8000-000000000001','strap-hub','https://home.example.test/mcp','connected'),
  ('53900000-0000-4000-8000-000000000002','other-hub','https://other.example.test/mcp','connected');
insert into atum_private.drive_mappings(principal,issuer,subject,opencloud_user_id,personal_space_id,state) values
  ('53900000-0000-4000-8000-000000000001','https://auth.example.test',repeat('0',26),'drive-user','drive-space','active');
insert into atum.app_subjects(id,app_id,principal,subject_token) values
  ('53900000-0000-4000-8000-000000000021','00000000-0000-4000-8000-000000000001','53900000-0000-4000-8000-000000000001',atum.new_pairwise_subject_token());
insert into atum.app_installations(app_id,principal,subject_id) values
  ('00000000-0000-4000-8000-000000000001','53900000-0000-4000-8000-000000000001','53900000-0000-4000-8000-000000000021');

create function pg_temp.registry() returns jsonb language sql as $$
  select atum.account_connections('53900000-0000-4000-8000-000000000001')
$$;
create function pg_temp.connection(p_id text) returns jsonb language sql as $$
  select c from jsonb_array_elements(pg_temp.registry()->'connections') c where c->>'id'=p_id
$$;
create function pg_temp.report(p_provider text,p_state text,p_at bigint,p_extra jsonb default '{}') returns jsonb language sql as $$
  select atum.device_service_work_subscription_report('53900000-0000-4000-8000-000000000001',
    jsonb_build_object('operation','work_subscription_report','accountId','53900000-0000-4000-8000-000000000001',
      'deviceServiceId','53900000-0000-4000-8000-000000000011','provider',p_provider,'state',p_state,'routeEpoch',1,'observedAt',p_at)||p_extra)
$$;

select is(pg_temp.registry()->>'profile','atum.account-connections/1','the response identifies the registry contract');
select results_eq(
  $$select c->>'id' from jsonb_array_elements(pg_temp.registry()->'connections') c where c->>'status'='connected' order by 1$$,
  $$values ('app:troly'::text),('drive'),('google'),('home_hub:strap-hub'),('opencode_go'),('owner_chats')$$,
  'the cloud registry uses the owner’s existing records');
select ok(jsonb_array_length(pg_temp.connection('opencode_go')->'models')>0,'OpenCode Go uses the existing catalog');
select is(pg_temp.connection('claude')->>'status','not_connected','the absent plan has a row and no inferred login');

select is(pg_temp.report('codex','connected',100,'{"models":[{"id":"gpt-test","displayName":"GPT Test"}]}')->>'provider','codex','Codex reports its catalog');
select is(pg_temp.report('claude','connected',100,'{"models":[{"id":"claude-test","displayName":"Claude Test"}]}')->>'provider','claude','Claude reports its catalog');
select is(pg_temp.report('antigravity','connected',100,'{"models":[{"id":"gemini-test","displayName":"Gemini Test"}]}')->>'provider','antigravity','Antigravity reports its catalog');
select is(pg_temp.connection('claude')->'devices'->0->>'displayName','Test Mac','a connected plan names the Mac');
select is(pg_temp.connection('antigravity')->'models','[{"id":"gemini-test","displayName":"Gemini Test"}]'::jsonb,'the registry exposes safe model descriptors');

select is(pg_temp.report('codex','connected',101)->>'state','connected','the pre-C3 report still succeeds');
select is(pg_temp.connection('codex')->'models'->0->>'id','gpt-test','the pre-C3 report preserves a known catalog');
select is((atum.device_service_work_subscription_state('53900000-0000-4000-8000-000000000001','{"operation":"work_subscription_read"}')->'facts'),
  '[{"deviceServiceId":"53900000-0000-4000-8000-000000000011","provider":"codex","status":"connected","observedAt":101,"displayName":"Test Mac"}]'::jsonb,
  'legacy Work read remains Codex-only with the original fields');
select is(pg_temp.report('claude','disconnected',102)->>'state','disconnected','sign-out is acknowledged in one report');
select is(pg_temp.connection('claude')->>'status','not_connected','sign-out clears the plan status immediately');
select is(pg_temp.connection('claude')->'models','[]'::jsonb,'sign-out clears the reported catalog');
select is(pg_temp.report('claude','connected',101)->>'state','disconnected','an older report cannot resurrect the plan');

update atum_private.work_subscription_facts set recorded_at=now()-interval '24 hours 1 second' where provider='antigravity';
select is(pg_temp.connection('antigravity')->'devices'->0->>'status','stale','the platform receipt time controls freshness');
select is(pg_temp.connection('antigravity')->'reach'->>'chat','relay','last-known stale plans retain relay reach');

select throws_ok($$select pg_temp.report('claude','connected',103,'{"models":[{"id":"m","displayName":"x@example.test"}]}')$$,
  'P0001','matrix_invalid','SQL refuses report labels containing email');
select throws_ok($$select pg_temp.report('claude','connected',103,'{"models":[{"id":"m","displayName":"Model","token":"fixture"}]}')$$,
  'P0001','matrix_invalid','SQL refuses surplus nested credential fields');
select throws_ok($$select pg_temp.report('codex','connected',103,'{"deviceServiceId":"53900000-0000-4000-8000-000000000012"}')$$,
  'P0001','matrix_not_found','the owner cannot report another account’s Mac');
select throws_ok($$select atum.account_connections('53900000-0000-4000-8000-000000000003')$$,
  'P0001','matrix_denied','an agent principal cannot be used as an owner');
select ok(not has_function_privilege('authenticated','atum.account_connections(uuid)','EXECUTE')
  and has_function_privilege('service_role','atum.account_connections(uuid)','EXECUTE'),
  'only the service can select an owner');
select ok(pg_temp.registry()::text !~ 'ciphertext|example.test|drive-space|matrix_user|token|email',
  'the projected response contains no credential, endpoint or login metadata');

select is(pg_temp.report('claude','connected',104,
  '{"models":[{"id":"sonnet","displayName":"Sonnet","efforts":["high","xhigh","max"],"defaultEffort":"high"}]}')->>'state',
  'connected','the Mac can publish its native model levels');
select is((atum.device_service_work_subscription_state('53900000-0000-4000-8000-000000000001',
  '{"operation":"work_subscription_read","provider":"claude","modelEfforts":true}')->'facts'->0->'models'->0->'efforts'),
  '["high","xhigh","max"]'::jsonb, 'the extended account read preserves that Mac’s levels');
select is((atum.device_service_work_subscription_state('53900000-0000-4000-8000-000000000001',
  '{"operation":"work_subscription_read","provider":"claude"}')->'facts'->0->'models'),
  '[{"id":"sonnet","displayName":"Sonnet"}]'::jsonb, 'the legacy Work read returns identity only');
select is(pg_temp.connection('claude')->'models','[{"id":"sonnet","displayName":"Sonnet"}]'::jsonb,
  'the shared connection registry retains its legacy shape');
select throws_ok($$select pg_temp.report('claude','connected',105,
  '{"models":[{"id":"sonnet","displayName":"Sonnet","efforts":["xhigh"],"defaultEffort":"high"}]}')$$,
  'P0001','matrix_invalid','a default must be one of the model’s own levels');

select * from finish();
rollback;
