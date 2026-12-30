\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir fixtures/0465_hermes_chats.seed.sql

create function pg_temp.selection(p_old boolean default false) returns jsonb language plpgsql as $$
begin
 if p_old then return atum.host_model_selection_pre_0493('46500000-0000-4000-8000-000000000003',
 '46500000-0000-4000-8000-000000000004',repeat('a',64),current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,1);end if;
 return atum.host_model_selection('46500000-0000-4000-8000-000000000003',
 '46500000-0000-4000-8000-000000000004',repeat('a',64),current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,1);
end $$;
select is(pg_temp.selection(),pg_temp.selection(true),'default pre/post byte-compatible');
insert into atum_private.matrix_chatgpt_model_choices(owner,agent,model,effort)
 values(current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,'gpt-owner-choice','high');
select is(pg_temp.selection(),pg_temp.selection(true),'ChatGPT without confirmation/relay pre/post byte-compatible');
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
    identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
    matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state,created_at,revoked_at)
select id,owner,label,'26.6.2',identity_key,atum_private.key_id(identity_key),approval_key,
  atum_private.key_id(approval_key),'@owner:authority.test',matrix_device,
  'aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,array['terminal'],array['test-controller'],'active',clock_timestamp(),null
from (values
  ('33600000-0000-4000-8000-000000000001'::uuid,current_setting('ch.owner')::uuid,'Relay Mac','RELAY-MAC',decode(repeat('51',91),'hex'),decode(repeat('52',91),'hex')),
  ('33600000-0000-4000-8000-000000000002'::uuid,current_setting('ch.owner')::uuid,'Other Mac','OTHER-MAC',decode(repeat('61',91),'hex'),decode(repeat('62',91),'hex'))
) d(id,owner,label,matrix_device,identity_key,approval_key);

insert into atum_private.chatgpt_relays(owner,device_service_id,revision,state,selected_at)
 values(current_setting('ch.owner')::uuid,'33600000-0000-4000-8000-000000000001',1,'enabled',now());
select is(pg_temp.selection()-'chatgpt_relay',pg_temp.selection(true),'enabled relay adds only coordinator-required relay metadata without confirmation');
select atum.provider_training_confirmation(current_setting('ch.owner')::uuid,'confirm',jsonb_build_object(
 'wordingVersion','chatgpt-google-v1','transferWordingVersion','chatgpt-google-transfer-v1',
 'connectionId',(select connection_id from atum_private.chatgpt_relays where owner=current_setting('ch.owner')::uuid)));
-- Exact named shapes consumed by app@7d51e0b1f3 current_confirmation/relay_identity.
select is(pg_temp.selection()->'chatgpt_relay',jsonb_build_object(
 'connection_id',(select connection_id from atum_private.chatgpt_relays where owner=current_setting('ch.owner')::uuid),
 'revision',1),'app relay identity has exactly connection_id and revision');
select is(pg_temp.selection()->'chatgpt_google',jsonb_build_object(
 'current',true,'wording_version','chatgpt-google-v1',
 'connection_id',(select connection_id from atum_private.chatgpt_relays where owner=current_setting('ch.owner')::uuid),
 'revision',1),'app confirmation has exactly current wording_version connection_id revision');
select is(pg_temp.selection()->'chatgpt_google'->>'current','true','personal host projects current confirmation');
select is(pg_temp.selection()-'chatgpt_google'-'chatgpt_relay',pg_temp.selection(true),'existing fields unchanged with confirmation');
select is(pg_temp.selection()->'chatgpt_google'->>'connection_id',pg_temp.selection()->'chatgpt_relay'->>'connection_id','policy and relay share UUID');
update atum_private.chatgpt_relays set revision=2 where owner=current_setting('ch.owner')::uuid;
select is(pg_temp.selection()->'chatgpt_google'->>'current','true','same-device revision keeps confirmation');
update atum_private.chatgpt_relays set device_service_id='33600000-0000-4000-8000-000000000002' where owner=current_setting('ch.owner')::uuid;
select is(pg_temp.selection()->'chatgpt_google'->>'current','false','device replacement invalidates confirmation');
select isnt(pg_temp.selection()->'chatgpt_google'->>'connection_id',pg_temp.selection()->'chatgpt_relay'->>'connection_id','confirmation emits bound UUID after replacement');
delete from atum_private.matrix_chatgpt_model_choices where owner=current_setting('ch.owner')::uuid;
select is(pg_temp.selection(),pg_temp.selection(true),'managed choice unaffected by account confirmation');
insert into atum_private.provider_connections(owner,provider,revision,state,secret_ciphertext,key_version,connected_at)
 values(current_setting('ch.owner')::uuid,'opencode_go',1,'connected','v1.'||repeat('a',16)||'.'||repeat('b',22)||'.'||repeat('c',32),1,now());
insert into atum_private.matrix_subscription_model_choices(owner,agent,provider,model,effort,connection_revision)
 values(current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,'opencode_go','glm-5.2','high',1);
select is(pg_temp.selection(),pg_temp.selection(true),'OpenCode pre/post byte-compatible');
update atum_private.provider_connections set state='revoked',secret_ciphertext=null,key_version=null,connected_at=null,revoked_at=now()
 where owner=current_setting('ch.owner')::uuid;
select is(pg_temp.selection(),pg_temp.selection(true),'fallback marker pre/post byte-compatible');
select ok(not has_function_privilege('service_role','atum.host_model_selection_pre_0493(uuid,uuid,text,uuid,uuid,bigint)','EXECUTE'),'predecessor private');
-- Isolate wrapper policy from predecessor binding guards for ineligible enrollment.
create or replace function atum.host_model_selection_pre_0493(p_computer uuid,p_incarnation uuid,p_digest text,
 p_owner uuid,p_agent uuid,p_generation bigint) returns jsonb language sql as $$
 select '{"provider":"openai-codex","model":"test-model","effort":"high"}'::jsonb
$$;
update atum_private.cloud_enrollments set kind='company_ai' where owner=current_setting('ch.owner')::uuid;
select ok(not (pg_temp.selection() ? 'chatgpt_relay'),'ineligible enrollment gets no personal relay');
select * from finish();
rollback;
