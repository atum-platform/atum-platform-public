-- 0337: one direct-operator account-erasure slice removes all owner-keyed subscription,
-- ChatGPT relay, coarse location and time-zone state while preserving every other owner.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
begin execute p_sql;return 'no error';exception when others then return sqlstate||'/'||sqlerrm||'/';end $$;

select set_config('e.other',atum.matrix_resolve_principal(
  'https://erasure.test/','ERASURE-OTHER')->>'principal',true);
select set_config('e.other_agent',atum.matrix_assign_agent(current_setting('e.other')::uuid,
  'https://erasure.test/','erasure-other-agent','@erasure-other-agent:erasure.test')::text,true);

-- A second real agent lets one owner hold one OpenCode Go and one ChatGPT-plan choice at once.
select set_config('e.create_request','33700000-0000-4000-8000-000000000001',true);
select set_config('e.create_username',(atum.matrix_agent_create_begin(current_setting('f.owner')::uuid,
  current_setting('e.create_request')::uuid,'Relay agent'))->>'username',true);
select set_config('e.relay_agent',(atum.matrix_agent_create_finish(current_setting('f.owner')::uuid,
  current_setting('e.create_request')::uuid,'https://authority.test/',current_setting('e.create_username'),
  '@'||current_setting('e.create_username')||':authority.test')#>>'{agent,principal}'),true);

-- One selected Mac for each owner. The fixture keys are synthetic and contain no credentials.
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
    identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
    matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state,created_at,revoked_at)
select id,owner,label,'26.6.2',identity_key,atum_private.key_id(identity_key),approval_key,
  atum_private.key_id(approval_key),matrix_user,matrix_device,
  fingerprint,1,array['terminal'],array['test-controller'],'active',clock_timestamp(),null
from (values
  ('33700000-0000-4000-8000-000000000010'::uuid,current_setting('f.owner')::uuid,
    'Erased Mac','@erased:authority.test','ERASED-MAC',decode(repeat('71',91),'hex'),
    decode(repeat('72',91),'hex'),'aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho'),
  ('33700000-0000-4000-8000-000000000011'::uuid,current_setting('e.other')::uuid,
    'Other Mac','@other:erasure.test','OTHER-MAC',decode(repeat('81',91),'hex'),
    decode(repeat('82',91),'hex'),'bI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho')
) d(id,owner,label,matrix_user,matrix_device,identity_key,approval_key,fingerprint);

select set_config('e.cipher','v1.'||repeat('A',16)||'.'||repeat('B',22)||'.'||repeat('C',40),true);
select atum.provider_connection_connect(current_setting('f.owner')::uuid,jsonb_build_object(
  'profile','atum.provider-connections/1','requestId','33700000-0000-4000-8000-000000000020',
  'provider','opencode_go','secretCiphertext',current_setting('e.cipher'),'keyVersion',1));
select atum.provider_connection_connect(current_setting('e.other')::uuid,jsonb_build_object(
  'profile','atum.provider-connections/1','requestId','33700000-0000-4000-8000-000000000021',
  'provider','opencode_go','secretCiphertext',current_setting('e.cipher'),'keyVersion',1));

select atum.chatgpt_relay_enable(current_setting('f.owner')::uuid,jsonb_build_object(
  'profile','atum.chatgpt-relay/1','requestId','33700000-0000-4000-8000-000000000030',
  'deviceServiceId','33700000-0000-4000-8000-000000000010','models',jsonb_build_array(
    jsonb_build_object('id','gpt-5.6-luna','displayName','GPT-5.6 Luna',
      'efforts','["low","medium","high"]'::jsonb,'defaultEffort','medium',
      'contextBudget',196608,'outputBudget',16384))));
select atum.chatgpt_relay_enable(current_setting('e.other')::uuid,jsonb_build_object(
  'profile','atum.chatgpt-relay/1','requestId','33700000-0000-4000-8000-000000000031',
  'deviceServiceId','33700000-0000-4000-8000-000000000011','models',jsonb_build_array(
    jsonb_build_object('id','gpt-5.6-luna','displayName','GPT-5.6 Luna',
      'efforts','["low","medium","high"]'::jsonb,'defaultEffort','medium',
      'contextBudget',196608,'outputBudget',16384))));

insert into atum_private.matrix_subscription_model_choices(
    owner,agent,provider,model,effort,connection_revision)
select current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  'opencode_go','glm-5.2','high',revision
from atum_private.provider_connections
where owner=current_setting('f.owner')::uuid and provider='opencode_go';
insert into atum_private.matrix_chatgpt_model_choices(owner,agent,model,effort)
  values(current_setting('f.owner')::uuid,current_setting('e.relay_agent')::uuid,
    'gpt-5.6-luna','medium');
insert into atum_private.matrix_subscription_model_choices(
    owner,agent,provider,model,effort,connection_revision)
select current_setting('e.other')::uuid,current_setting('e.other_agent')::uuid,
  'opencode_go','glm-5.2','medium',revision
from atum_private.provider_connections
where owner=current_setting('e.other')::uuid and provider='opencode_go';

-- Turn the fixture grant into an OpenCode Go grant, then clone its complete current-row shape for
-- a second invocation bound to the ChatGPT relay. This crosses the real 0335/0336 constraints.
update atum_private.cloud_model_grants g set
  model_source='opencode_go',subscription_model='glm-5.2',
  subscription_connection_revision=c.revision,model_max_turn_micro_protons=0,
  relay_device_service_id=null,relay_revision=null
from atum_private.provider_connections c
where g.owner=current_setting('f.owner')::uuid and c.owner=g.owner and c.provider='opencode_go';
insert into atum.matrix_invocations
select (jsonb_populate_record(null::atum.matrix_invocations,to_jsonb(i)||jsonb_build_object(
  'event','$provider-erasure-chatgpt','fence','33700000-0000-4000-8000-000000000040',
  'transaction_id',null,'published_event',null,'provider_dispatched_at',null))).*
from atum.matrix_invocations i where i.fence=current_setting('f.invocation')::uuid;
insert into atum_private.cloud_model_grants
select (jsonb_populate_record(null::atum_private.cloud_model_grants,to_jsonb(g)||jsonb_build_object(
  'token_digest',repeat('7',64),'invocation','33700000-0000-4000-8000-000000000040',
  'reservation','33700000-0000-4000-8000-000000000041',
  'lease_token','33700000-0000-4000-8000-000000000042','model_alias','chatgpt-plan',
  'model_choice','chatgpt-plan','model_source','chatgpt_plan',
  'subscription_model','gpt-5.6-luna','subscription_connection_revision',null,
  'relay_device_service_id','33700000-0000-4000-8000-000000000010','relay_revision',1,
  'model_max_turn_micro_protons',0))).*
from atum_private.cloud_model_grants g where g.owner=current_setting('f.owner')::uuid;
insert into atum_private.provider_connection_edge_calls(token_digest,owner,calls)
  select token_digest,owner,1 from atum_private.cloud_model_grants
  where owner=current_setting('f.owner')::uuid and model_source='opencode_go';

select ok(atum.owner_time_zone_report(current_setting('f.owner')::uuid,'Asia/Ho_Chi_Minh'),
  'deleted owner fixture records a time zone');
select ok(atum.owner_location_report(current_setting('f.owner')::uuid,'Ho Chi Minh City',null,'VN',
  'Asia/Ho_Chi_Minh','edge'),'deleted owner fixture records a coarse location');
select ok(atum.owner_time_zone_report(current_setting('e.other')::uuid,'Europe/Berlin'),
  'surviving owner fixture records a time zone');
select ok(atum.owner_location_report(current_setting('e.other')::uuid,'Berlin',null,'DE',
  'Europe/Berlin','edge'),'surviving owner fixture records a coarse location');

select is((select count(*)::int from atum_private.cloud_model_grants
  where owner=current_setting('f.owner')::uuid and model_source in ('opencode_go','chatgpt_plan')),2,
  'the erased account begins with both subscription grant sources');
select ok((select count(*)=1 from atum_private.matrix_subscription_model_choices
    where owner=current_setting('f.owner')::uuid)
  and (select count(*)=1 from atum_private.matrix_chatgpt_model_choices
    where owner=current_setting('f.owner')::uuid),
  'the erased account begins with both subscription choice sources');

-- Account deletion may follow suspension; erasure must not depend on active route authority.
update atum.principals set state='suspended' where id=current_setting('f.owner')::uuid;
select is(atum_private.operator_erase_account_provider_location_state(
  current_setting('f.owner')::uuid),true,'the operator account-erasure slice removes owned state');

select is((select count(*)::int from atum_private.provider_connections
  where owner=current_setting('f.owner')::uuid),0,'no provider connection or ciphertext survives');
select is((select count(*)::int from atum_private.provider_connection_requests
  where owner=current_setting('f.owner')::uuid),0,'no provider request survives');
select is((select count(*)::int from atum_private.provider_connection_edge_calls
  where owner=current_setting('f.owner')::uuid),0,'no provider turn counter survives');
select is((select count(*)::int from atum_private.provider_connection_audit
  where owner=current_setting('f.owner')::uuid),0,'no provider audit row survives account erasure');
select is((select count(*)::int from atum_private.matrix_subscription_model_choices
  where owner=current_setting('f.owner')::uuid),0,'no OpenCode Go model choice survives');
select is((select count(*)::int from atum_private.cloud_model_grants
  where owner=current_setting('f.owner')::uuid and model_source in ('opencode_go','chatgpt_plan')),0,
  'no subscription model grant survives');
select is((select count(*)::int from atum_private.chatgpt_relays
  where owner=current_setting('f.owner')::uuid),0,'no ChatGPT relay row survives');
select is((select count(*)::int from atum_private.chatgpt_relay_models
  where owner=current_setting('f.owner')::uuid),0,'no ChatGPT relay model survives');
select is((select count(*)::int from atum_private.chatgpt_relay_requests
  where owner=current_setting('f.owner')::uuid),0,'no ChatGPT relay request survives');
select is((select count(*)::int from atum_private.chatgpt_relay_audit
  where owner=current_setting('f.owner')::uuid),0,'no ChatGPT relay audit row survives');
select is((select count(*)::int from atum_private.matrix_chatgpt_model_choices
  where owner=current_setting('f.owner')::uuid),0,'no ChatGPT-plan model choice survives');
select is((select count(*)::int from atum_private.owner_locations
  where owner=current_setting('f.owner')::uuid),0,'no coarse owner location survives');
select is((select count(*)::int from atum_private.owner_time_zones
  where owner=current_setting('f.owner')::uuid),0,'no owner time zone survives');
select ok((select state='suspended' from atum.principals where id=current_setting('f.owner')::uuid),
  'the erasure slice retains the principal tombstone candidate');

select is(atum_private.operator_erase_account_provider_location_state(
  current_setting('f.owner')::uuid),false,'repeating the operator erasure is an idempotent no-op');
select ok(not exists(select 1 from atum_private.provider_connection_audit
    where owner=current_setting('f.owner')::uuid)
  and not exists(select 1 from atum_private.chatgpt_relay_audit
    where owner=current_setting('f.owner')::uuid),
  'an idempotent retry leaves no synthetic erase audit row');

select matches(pg_temp.err($$select atum_private.operator_erase_account_provider_location_state(
  current_setting('e.other')::uuid)$$),'^P0001/matrix_denied/',
  'the operator eraser refuses an account that has not been fenced out of active state');

select ok((select secret_ciphertext=current_setting('e.cipher') from atum_private.provider_connections
    where owner=current_setting('e.other')::uuid and provider='opencode_go')
  and (select count(*)=1 from atum_private.provider_connection_requests
    where owner=current_setting('e.other')::uuid)
  and (select count(*)=1 from atum_private.matrix_subscription_model_choices
    where owner=current_setting('e.other')::uuid)
  and (select state='enabled' from atum_private.chatgpt_relays
    where owner=current_setting('e.other')::uuid)
  and (select count(*)=1 from atum_private.chatgpt_relay_models
    where owner=current_setting('e.other')::uuid)
  and (select count(*)=1 from atum_private.chatgpt_relay_requests
    where owner=current_setting('e.other')::uuid)
  and exists(select 1 from atum_private.owner_locations where owner=current_setting('e.other')::uuid)
  and exists(select 1 from atum_private.owner_time_zones where owner=current_setting('e.other')::uuid),
  'erasing one account leaves every non-deleted account row untouched');

select matches(pg_temp.err($$select atum_private.operator_erase_account_provider_location_state(null)$$),
  '^P0001/matrix_invalid/','the operator eraser rejects an absent principal');
select matches(pg_temp.err($$select atum_private.operator_erase_account_provider_location_state(
  current_setting('f.agent')::uuid)$$),'^P0001/matrix_denied/','the operator eraser rejects an agent');
select ok(not has_function_privilege('public',
    'atum_private.operator_erase_account_provider_location_state(uuid)','EXECUTE')
  and not has_function_privilege('service_role',
    'atum_private.operator_erase_account_provider_location_state(uuid)','EXECUTE')
  and has_function_privilege('service_role','atum.provider_connection_erase(uuid)','EXECUTE')
  and has_function_privilege('service_role','atum.chatgpt_relay_erase(uuid)','EXECUTE')
  and not has_function_privilege('public','atum.provider_connection_erase(uuid)','EXECUTE')
  and not has_function_privilege('public','atum.chatgpt_relay_erase(uuid)','EXECUTE'),
  'only the direct database operator reaches the aggregate eraser and PUBLIC reaches no eraser');

select * from finish();
rollback;
