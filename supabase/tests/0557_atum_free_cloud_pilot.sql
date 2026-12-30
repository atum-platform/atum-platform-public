\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(14);
\ir fixtures/0465_hermes_chats.seed.sql

select ok(not atum_private.google_data_allowed(current_setting('ch.owner')::uuid,'openrouter_free'),
  'Free is unavailable for Google data');
select ok(atum_private.google_data_allowed(current_setting('ch.owner')::uuid,'opencode_go'),
  'existing provider keeps its Google policy');
select is(atum_private.agent_runtime_google_refusal(
  current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid),
  null,'existing selection passes Google admission');
select set_config('free.other_owner',atum.matrix_resolve_principal('https://chats.invalid','FREEOTHER')->>'principal',true);
select set_config('free.sibling',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('free.sibling')::uuid,'agent');
insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user)
values(current_setting('ch.owner')::uuid,current_setting('free.sibling')::uuid,
  'https://chats.invalid','FREESIBLING','@free-sibling:chats.invalid');
insert into atum.assistants(owner_principal,principal,identity_id,display_name,is_default)
values(current_setting('ch.owner')::uuid,current_setting('free.sibling')::uuid,gen_random_uuid(),'Free sibling',false);
select set_config('free.foreign',atum.matrix_assign_agent(current_setting('free.other_owner')::uuid,
  'https://chats.invalid','FREEFOREIGN','@free-foreign:chats.invalid')::text,true);
insert into atum.matrix_executors(id,owner,agent,device,operation_id,state,kind)
select gen_random_uuid(),owner,agent,'FREE-'||agent::text,gen_random_uuid(),'active','cloud'
from (values (current_setting('ch.owner')::uuid,current_setting('free.sibling')::uuid),
  (current_setting('free.other_owner')::uuid,current_setting('free.foreign')::uuid)) a(owner,agent);
insert into atum_private.cloud_enrollments(owner,agent,kind,executor,controller,request_id,
  request_hash,disclosure_version,state,trust)
select owner,agent,'cloud',id,'46500000-0000-4000-8000-000000000010',gen_random_uuid(),
  repeat('e',64),1,'active','trusted'
from atum.matrix_executors where agent in (current_setting('free.sibling')::uuid,current_setting('free.foreign')::uuid);

-- Simulate a legacy grant already present when an agent moves to the native runtime.
insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,
  agent_device,fence,state,expires_at)
select '!free:chats.invalid','$free',agent,owner,executor,repeat('d',64),'SD','AD',
  '55700000-0000-4000-8000-000000000001','dispatched',now()+interval '1 hour'
from atum_private.cloud_enrollments where agent=current_setting('free.foreign')::uuid;
insert into atum_private.cloud_model_grants(token_digest,owner,agent,enrollment,executor,controller,
  invocation,reservation,lease_token,aliases,ceiling_micro_protons,funding,expires_at)
select repeat('e',64),owner,agent,id,executor,controller,'55700000-0000-4000-8000-000000000001',
  gen_random_uuid(),gen_random_uuid(),'["default"]',50000,'wallet',now()+interval '1 hour'
from atum_private.cloud_enrollments where agent=current_setting('free.foreign')::uuid;

insert into atum_private.agent_runtime(agent,owner,runtime,generation,computer,incarnation,image,home_root,credential_binding)
select agent,owner,'hermes',1,'46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',
  'hermes:test','/agents/'||agent::text,'opaque'
from atum.matrix_executors where agent in (current_setting('free.sibling')::uuid,current_setting('free.foreign')::uuid);

select set_config('free.policy',(select policy_digest from atum_private.matrix_model_policy where singleton),true);
select set_config('free.cipher','v1.'||repeat('a',16)||'.'||repeat('b',22)||'.'||repeat('c',24),true);
select set_config('free.model','nvidia/nemotron-3-ultra-550b-a55b:free',true);
insert into atum_private.matrix_subscription_model_choices(owner,agent,provider,model,effort,connection_revision)
values(current_setting('free.other_owner')::uuid,current_setting('free.foreign')::uuid,
  'openrouter_free',current_setting('free.model'),'medium',1);
create function pg_temp.host_selection() returns jsonb language sql as $$
  select atum.host_model_selection('46500000-0000-4000-8000-000000000003',
    '46500000-0000-4000-8000-000000000004',repeat('a',64),
    current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,1)
$$;
create function pg_temp.error_diagnostics(p_sql text) returns text language plpgsql as $$
declare detail text;
begin
  execute p_sql;
  return 'no error';
exception when others then
  get stacked diagnostics detail = pg_exception_detail;
  return sqlstate||'/'||sqlerrm||'/'||detail;
end $$;

set local role service_role;
select atum.provider_connection_connect(current_setting('ch.owner')::uuid,
  jsonb_build_object('profile','atum.provider-connections/1','provider','openrouter_free',
    'requestId',gen_random_uuid(),'secretCiphertext',current_setting('free.cipher'),'keyVersion',1,
    'keyHash',repeat('f',64)))#>>'{connections,0,state}' as connected \gset
select atum.provider_connection_status(current_setting('ch.owner')::uuid,'openrouter_free')
  #>'{connections,0,eligibleAgents}' ? current_setting('free.sibling') as sibling_eligible \gset
select atum.matrix_model_destination_write(current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,
  jsonb_build_object('profile','atum.model-choice/1.4','requestId',gen_random_uuid(),'expectedRevision',0,
    'policyDigest',current_setting('free.policy'),'choice',jsonb_build_object('destination','cloud',
      'source','openrouter_free','model',current_setting('free.model'),'effort','medium'))) as choice \gset
select coalesce(atum.provider_openrouter_free_borrow(current_setting('ch.owner')::uuid,
  current_setting('ch.agent')::uuid)->>'sealed' = current_setting('free.cipher'),false) as borrowed \gset
select atum.provider_openrouter_free_borrow(current_setting('ch.owner')::uuid,
  current_setting('free.sibling')::uuid) as non_free \gset
select atum.provider_openrouter_free_borrow(current_setting('ch.owner')::uuid,
  current_setting('free.foreign')::uuid) as cross_owner \gset
select pg_temp.host_selection()->>'provider' as selected \gset
reset role;
select is(:'connected'::text,'connected','service_role can connect a sealed Free key');
select ok(:'sibling_eligible'::boolean,'the same-owner non-Free agent is otherwise eligible');
select ok(not (:'choice'::jsonb ? '_modelChoiceError'),'service_role can save the Free choice');
select ok(:'borrowed'::boolean,'the eligible Free agent borrows its owner key');
select is(:'non_free'::jsonb,'{"state":"disconnected"}'::jsonb,'a non-Free agent cannot borrow the key');
select is(:'cross_owner'::jsonb,'{"state":"disconnected"}'::jsonb,'a foreign agent cannot borrow the key');
select is(:'selected'::text,'openrouter_free','the admitted runtime selects Free before revoke');

-- This function is internal to the definer dispatch path and has no service_role grant.
select is(pg_temp.error_diagnostics($$select atum_private.matrix_model_apply_grant(
  '{}'::jsonb,'55700000-0000-4000-8000-000000000001')$$),
  'P0001/matrix_denied/native_s2_required','Free refuses a legacy grant before billing');

set local role service_role;
select atum.provider_connection_revoke(current_setting('ch.owner')::uuid,
  jsonb_build_object('profile','atum.provider-connections/1','provider','openrouter_free',
    'requestId',gen_random_uuid(),'expectedRevision',1))#>>'{connections,0,state}' as revoked \gset
select pg_temp.error_diagnostics('select pg_temp.host_selection()') as after_revoke \gset
reset role;
select is(:'revoked'::text,'disconnected','service_role can revoke the Free connection');
select is(:'after_revoke'::text,'42501/runtime_ineligible/','host selection rejects a revoked Free key');
select is(atum_private.agent_runtime_google_refusal(
  current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid),
  'not_eligible','the agent selection blocks Google even without an active Free connection');
select * from finish();
rollback;
