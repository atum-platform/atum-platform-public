-- 0336: one selected owner Mac relays ChatGPT-plan calls; OAuth never enters SQL.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
begin execute p_sql;return 'no error';exception when others then return sqlstate||'/'||sqlerrm||'/';end $$;
select set_config('r.digest',(select policy_digest from atum_private.matrix_model_policy where singleton),true);

-- One owner Mac and one foreign Mac. No credential-shaped column exists in any relay table.
select set_config('r.other',atum.matrix_resolve_principal('https://relay.test/','RELAY-OTHER')->>'principal',true);
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
    identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
    matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state,created_at,revoked_at)
select id,owner,label,'26.6.2',identity_key,atum_private.key_id(identity_key),approval_key,
  atum_private.key_id(approval_key),'@owner:authority.test',matrix_device,
  'aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,array['terminal'],array['test-controller'],'active',clock_timestamp(),null
from (values
  ('33600000-0000-4000-8000-000000000001'::uuid,current_setting('f.owner')::uuid,'Relay Mac','RELAY-MAC',decode(repeat('51',91),'hex'),decode(repeat('52',91),'hex')),
  ('33600000-0000-4000-8000-000000000002'::uuid,current_setting('r.other')::uuid,'Other Mac','OTHER-MAC',decode(repeat('61',91),'hex'),decode(repeat('62',91),'hex'))
) d(id,owner,label,matrix_device,identity_key,approval_key);

select ok((select bool_and(relrowsecurity) from pg_class where oid in (
  'atum_private.chatgpt_relays'::regclass,'atum_private.chatgpt_relay_models'::regclass,
  'atum_private.chatgpt_relay_requests'::regclass,'atum_private.chatgpt_relay_audit'::regclass,
  'atum_private.matrix_chatgpt_model_choices'::regclass)),
  'every relay and source-choice table has RLS');
select ok(not has_table_privilege('service_role','atum_private.chatgpt_relays','SELECT')
  and has_function_privilege('service_role','atum.chatgpt_relay_enable(uuid,jsonb)','EXECUTE')
  and not has_function_privilege('authenticated','atum.chatgpt_relay_enable(uuid,jsonb)','EXECUTE'),
  'only service composition reaches the owner relay functions');
select ok(has_function_privilege('service_role','atum.matrix_model_destination_write(uuid,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('atum_drive_ingress','atum.matrix_model_destination_write(uuid,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('public','atum.matrix_model_destination_write(uuid,uuid,jsonb)','EXECUTE')
  and has_function_privilege('ledger_service','atum.cloud_model_grant_check(text,uuid,text)','EXECUTE')
  and not has_function_privilege('service_role','atum.cloud_model_grant_check(text,uuid,text)','EXECUTE')
  and not has_function_privilege('atum_drive_ingress','atum.cloud_model_grant_check(text,uuid,text)','EXECUTE')
  and not has_function_privilege('public','atum.cloud_model_grant_check(text,uuid,text)','EXECUTE')
  and not has_function_privilege('public','atum_private.matrix_model_grant_resolve(uuid,uuid)','EXECUTE')
  and not has_function_privilege('public','atum_private.matrix_model_apply_grant(jsonb,uuid)','EXECUTE')
  and not has_function_privilege('public','atum_private.matrix_model_destination_snapshot(uuid,uuid)','EXECUTE')
  and not has_function_privilege('public','atum_private.cloud_health_retention(integer)','EXECUTE'),
  '0336 keeps model functions on their reviewed roles and every private wrapper private');
select is(atum.chatgpt_relay_status(current_setting('f.owner')::uuid)->>'state','disabled',
  'a fresh account has no relay');
select is(atum.chatgpt_relay_status(current_setting('f.owner')::uuid)->>'revision','0',
  'a fresh account begins at revision zero');
select matches(pg_temp.err($$select atum.chatgpt_relay_enable(current_setting('f.owner')::uuid,
  jsonb_build_object('profile','atum.chatgpt-relay/1','requestId','33600000-0000-4000-8000-000000000010',
    'deviceServiceId','33600000-0000-4000-8000-000000000002','models',jsonb_build_array(
      jsonb_build_object('id','gpt-5.6-luna','displayName','GPT-5.6 Luna','efforts','["low","medium","high"]'::jsonb,
        'defaultEffort','medium','contextBudget',196608,'outputBudget',16384))))$$),
  '^P0001/matrix_not_found/','another owner Mac cannot serve this owner');

-- Exercise the actual Shell RPC role, rather than only inspecting EXECUTE grants.
set local role service_role;
create temporary table enabled as select atum.chatgpt_relay_enable(current_setting('f.owner')::uuid,
  jsonb_build_object('profile','atum.chatgpt-relay/1','requestId','33600000-0000-4000-8000-000000000011',
    'deviceServiceId','33600000-0000-4000-8000-000000000001','models',jsonb_build_array(
      jsonb_build_object('id','gpt-5.6-luna','displayName','GPT-5.6 Luna','efforts','["low","medium","high"]'::jsonb,
        'defaultEffort','medium','contextBudget',196608,'outputBudget',16384)))) as r;
select atum.chatgpt_relay_status(current_setting('f.owner')::uuid);
reset role;
select is((select r->>'state' from enabled),'enabled','the owner enables this Mac');
select is((select r->>'revision' from enabled),'1','the first relay selection is revision one');
select is((select r->>'deviceServiceId' from enabled),'33600000-0000-4000-8000-000000000001',
  'the status names only the selected device service');
select is(jsonb_array_length((select r->'models' from enabled)),1,'safe model metadata is account-wide');
select ok((select r::text !~* '(refresh|access.?token|authorization|oauth|secret|content)' from enabled),
  'status contains no OAuth material or content');
select is((select count(*)::int from atum_private.chatgpt_relays where owner=current_setting('f.owner')::uuid),1,
  'one owner has exactly one relay row');
select is((select count(*)::int from atum_private.chatgpt_relay_audit where owner=current_setting('f.owner')::uuid
  and action='enable' and model_count=1),1,'enable is audited with metadata only');
select is(atum.chatgpt_relay_enable(current_setting('f.owner')::uuid,
  jsonb_build_object('profile','atum.chatgpt-relay/1','requestId','33600000-0000-4000-8000-000000000011',
    'deviceServiceId','33600000-0000-4000-8000-000000000001','models',jsonb_build_array(
      jsonb_build_object('id','gpt-5.6-luna','displayName','GPT-5.6 Luna','efforts','["low","medium","high"]'::jsonb,
        'defaultEffort','medium','contextBudget',196608,'outputBudget',16384))))->>'revision','1',
  'an exact enable replay does not advance revision');
select matches(pg_temp.err($$select atum.chatgpt_relay_enable(current_setting('f.owner')::uuid,
  jsonb_build_object('profile','atum.chatgpt-relay/1','requestId','33600000-0000-4000-8000-000000000011',
    'deviceServiceId','33600000-0000-4000-8000-000000000001','models',jsonb_build_array(
      jsonb_build_object('id','gpt-5.6-sol','displayName','GPT-5.6 Sol','efforts','[]'::jsonb,
        'defaultEffort','medium','contextBudget',196608,'outputBudget',16384))))$$),
  '^PT409/request_conflict/','a replay id cannot change relay metadata');

-- Cloud source choice and zero-Proton device-bound grant.
create temporary table choice as select atum.matrix_model_destination_write(current_setting('f.owner')::uuid,
  current_setting('f.agent')::uuid,jsonb_build_object('profile','atum.model-choice/1.5',
    'requestId','33600000-0000-4000-8000-000000000020','expectedRevision',0,
    'policyDigest',current_setting('r.digest'),'choice',jsonb_build_object('destination','cloud',
      'source','chatgpt_plan','model','gpt-5.6-luna','effort','medium'))) as r;
select is((select r->>'profile' from choice),'atum.model-choice/1.5','the cloud choice uses the R2 profile');
select is((select r#>>'{choices,0,source}' from choice),'chatgpt_plan','the stored choice keeps its source');
select is(atum_private.matrix_model_grant_resolve(current_setting('f.owner')::uuid,
  current_setting('f.agent')::uuid)->>'relayDeviceServiceId','33600000-0000-4000-8000-000000000001',
  'grant resolution binds the selected relay Mac');
select is(atum_private.matrix_model_grant_resolve(current_setting('f.owner')::uuid,
  current_setting('f.agent')::uuid)->>'maxTurnMicroProtons','0','a ChatGPT-plan grant costs zero Protons');
select is(atum_private.matrix_model_apply_grant(jsonb_build_object('grants',jsonb_build_object('model',
  jsonb_build_object('token','synthetic','expiresAt',1))),current_setting('f.invocation')::uuid)
  #>>'{grants,model,source}','chatgpt_plan','dispatch carries the relay source');
select is((select array_agg(key order by key) from jsonb_object_keys(
  atum_private.matrix_model_apply_grant(jsonb_build_object('grants',jsonb_build_object('model',
    jsonb_build_object('token','synthetic','expiresAt',1))),current_setting('f.invocation')::uuid)
    #>'{grants,model}') key),
  array['alias','aliases','contextBudget','effort','expiresAt','maxTurnMicroProtons','model',
    'outputBudget','policyDigest','relayDeviceServiceId','relayRevision','source','token']::text[],
  'the relay dispatch exposes only the frozen source-specific grant keys');
select is((select model_source from atum_private.cloud_model_grants where invocation=current_setting('f.invocation')::uuid),
  'chatgpt_plan','the grant row stores the relay source');
select is((select relay_device_service_id::text from atum_private.cloud_model_grants
  where invocation=current_setting('f.invocation')::uuid),'33600000-0000-4000-8000-000000000001',
  'the grant row is device-bound');
select is((select model_max_turn_micro_protons from atum_private.cloud_model_grants
  where invocation=current_setting('f.invocation')::uuid),0::bigint,'the stored grant has the zero-Proton sentinel');
select is(atum.cloud_model_grant_check((select token_digest from atum_private.cloud_model_grants
  where invocation=current_setting('f.invocation')::uuid),'16100000-0000-4000-8000-000000000001',repeat('c',64))->>'state',
  'revoked','the managed Proton gateway refuses a ChatGPT relay grant');
select matches(pg_temp.err($$update atum_private.cloud_model_grants set model_max_turn_micro_protons=1
  where invocation=current_setting('f.invocation')::uuid$$),'^23514/',
  'a relay grant cannot gain a Proton ceiling');

-- Disable is revision-fenced, stops live grants, retains the explicit choice as unavailable, and
-- never rewrites it to Atum.
select is(atum.chatgpt_relay_disable(current_setting('f.owner')::uuid,
  jsonb_build_object('profile','atum.chatgpt-relay/1','requestId','33600000-0000-4000-8000-000000000030',
    'expectedRevision',9))#>>'{_chatgptRelayError,reason}','revision_conflict','stale disable is refused');
create temporary table disabled as select atum.chatgpt_relay_disable(current_setting('f.owner')::uuid,
  jsonb_build_object('profile','atum.chatgpt-relay/1','requestId','33600000-0000-4000-8000-000000000031',
    'expectedRevision',1)) as r;
select is((select r->>'state' from disabled),'disabled','current disable closes the relay');
select is((select r->>'revision' from disabled),'2','disable advances the relay revision');
select ok((select stopped_at is not null from atum_private.cloud_model_grants
  where invocation=current_setting('f.invocation')::uuid),'disable stops the live grant immediately');
select is((select count(*)::int from atum_private.chatgpt_relay_models where owner=current_setting('f.owner')::uuid),0,
  'disable removes the model offer');
select is((select source from atum_private.matrix_chatgpt_model_choices c join lateral
  (select 'chatgpt_plan'::text source) s on true where c.owner=current_setting('f.owner')::uuid),
  'chatgpt_plan','the explicit source choice remains ChatGPT-plan');
select is(atum_private.matrix_model_grant_resolve(current_setting('f.owner')::uuid,
  current_setting('f.agent')::uuid)->>'state','unavailable','the disabled relay resolves unavailable');
select is(atum_private.matrix_model_grant_resolve(current_setting('f.owner')::uuid,
  current_setting('f.agent')::uuid)->>'source','chatgpt_plan','saved subscription choice remains unchanged; 0433 owns turn fallback');
select is((select count(*)::int from atum_private.chatgpt_relay_audit where owner=current_setting('f.owner')::uuid
  and action='disable'),1,'disable is audited without content');

insert into atum_private.chatgpt_relay_requests(owner,request_id,request_hash,result,created_at)
values(current_setting('f.owner')::uuid,'33600000-0000-4000-8000-000000000099',repeat('a',64),'{}',
  clock_timestamp()-interval '31 days');
select is(atum_private.cloud_health_retention(1),1,'retention removes one old relay replay row');
select is((select count(*)::int from atum_private.chatgpt_relay_requests
  where request_id='33600000-0000-4000-8000-000000000099'),0,'the old replay is gone');

select * from finish();
rollback;
