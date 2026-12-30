\set ON_ERROR_STOP on
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
select ok((select native_protected from atum_private.google_agent_latches where agent=current_setting('ch.agent')::uuid),'0517 backfills an occupied latch using its predecessor attestation');
create function pg_temp.selection() returns jsonb language sql as $$
 select atum.host_model_selection('46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',repeat('a',64),current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,1) $$;
select is(pg_temp.selection()->'providerRouting','{"zdr":true,"data_collection":"deny"}'::jsonb,'real resolver selects native routing without witness');
update atum_private.google_mcp_settings set enabled=false;
select is(pg_temp.selection()->'native_protected','true'::jsonb,'ingress off does not remove assignment');
update atum_private.chat_key_policy_attestations set status='unknown';
select is(pg_temp.selection()->'native_protected','true'::jsonb,'unknown monitor does not deny enrolled route');
delete from atum_private.chat_key_policy_attestations;
select is(pg_temp.selection()->'native_protected','true'::jsonb,'absent monitor does not deny enrolled route');
select is(atum.host_model_selection('46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',repeat('a',64),current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,1,'image')->'native_protected','true'::jsonb,'media retains native enrollment without monitor');
update atum_private.chat_key_policy_attestations set status='ok';
update atum_private.hermes_usage_keys set state='{"final":true}';
select throws_ok($$select pg_temp.selection()$$,'42501','google_route_unavailable','all keys revoked refuse');
update atum_private.hermes_usage_keys set state='{}';
update atum_private.hermes_usage_keys set state='{"provider_disabled":true}';
select throws_ok($$select pg_temp.selection()$$,'42501','google_route_unavailable','disabled provider key refuses');
update atum_private.hermes_usage_keys set state='{}';
update atum_private.hermes_usage_keys set state='{"policy_violated":true}';
select throws_ok($$select pg_temp.selection()$$,'42501','google_route_unavailable','confirmed key policy violation refuses');
update atum_private.hermes_usage_keys set state='{"disable_reason":"funding_exhausted"}';
select throws_ok($$select pg_temp.selection()$$,'42501','google_route_unavailable','credential loss stop refuses');
select set_config('ch.other',atum.matrix_resolve_principal('https://chats.invalid','OTHEROWNER')->>'principal',true);
update atum_private.hermes_usage_keys set state='{}',payer=current_setting('ch.other')::uuid,audience_scope_id=current_setting('ch.other')::uuid;
select throws_ok($$select pg_temp.selection()$$,'42501','google_route_unavailable','another account scope cannot supply owner credentials');
update atum_private.hermes_usage_keys set payer=current_setting('ch.owner')::uuid,audience_scope_id=current_setting('ch.owner')::uuid;
select ok(not atum.google_owner_token_confirm(current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,1),'disconnected Google has no token authority');
select is(pg_temp.selection()->'native_protected','true'::jsonb,'disconnect retains protected model assignment');
select throws_ok($$select atum.host_model_selection('46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',repeat('a',64),gen_random_uuid(),current_setting('ch.agent')::uuid,1)$$,'P0001','runtime_binding_invalid','cross-owner selection refuses');
update atum_private.agent_runtime set desired='stopped';
select throws_ok($$select pg_temp.selection()$$,'P0001','runtime_binding_invalid','stopped runtime refuses');
update atum_private.agent_runtime set desired='running';
insert into atum_private.agent_source_gates(owner,revision,gates,last_request,last_request_hash)
 values(current_setting('ch.owner')::uuid,1,atum_private.agent_source_gate_default()||'{"google":false}'::jsonb,gen_random_uuid(),repeat('c',64))
 on conflict(owner) do update set gates=excluded.gates;
select is(atum_private.agent_runtime_google_refusal(current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid),'not_eligible','source-off refuses Google');
select is(pg_temp.selection()->'native_protected','true'::jsonb,'source-off retains protected assignment');

-- Real 0483 -> 0493 -> 0517 resolver, no mocked selection metadata.
insert into atum_private.matrix_chatgpt_model_choices(owner,agent,model,effort)
 values(current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,'gpt-owner-choice','high');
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

select atum.provider_training_confirmation(current_setting('ch.owner')::uuid,'confirm',jsonb_build_object(
 'wordingVersion','chatgpt-google-v1','transferWordingVersion','chatgpt-google-transfer-v1',
 'connectionId',(select connection_id from atum_private.chatgpt_relays where owner=current_setting('ch.owner')::uuid)));
update atum_private.hermes_usage_keys set state='{"final":true,"provider_disabled":true}';
select is(pg_temp.selection()->>'provider','openai-codex','current consented relay ignores unrelated revoked managed keys and source/ingress OFF');
select is(pg_temp.selection()->>'model','gpt-owner-choice','relay keeps selected model');
select is(pg_temp.selection()#>>'{chatgpt_google,connection_id}',pg_temp.selection()#>>'{chatgpt_relay,connection_id}','relay and consent bind same identity');
select ok(not (pg_temp.selection() ? 'native_protected'),'relay is not advertised as managed native provider');
select throws_ok($$select atum.host_model_selection('46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',repeat('a',64),current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,2)$$,'P0001','runtime_binding_invalid','current consent never bypasses generation');
select throws_ok($$select atum.host_model_selection('46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',repeat('a',64),gen_random_uuid(),current_setting('ch.agent')::uuid,1)$$,'P0001','runtime_binding_invalid','current consent never bypasses owner');
select throws_ok($$select atum.host_model_selection('46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',repeat('a',64),current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,1,'image')$$,'42501','google_route_unavailable','relay consent does not authorize revoked managed media credentials');
update atum_private.provider_training_confirmations set revoked_at=clock_timestamp();
select throws_ok($$select pg_temp.selection()$$,'42501','google_route_unavailable','revoked consent and revoked managed keys cannot route');
update atum_private.hermes_usage_keys set state='{}';
select is(pg_temp.selection()->>'provider','openrouter','revoked consent uses enrolled protected provider only');
select ok(not (pg_temp.selection() ? 'chatgpt_relay') and not (pg_temp.selection() ? 'chatgpt_google'),'managed result clears obsolete relay metadata');
update atum_private.provider_training_confirmations set revoked_at=null;
update atum_private.chatgpt_relays set device_service_id='33600000-0000-4000-8000-000000000002';
select is(pg_temp.selection()->>'provider','openrouter','changed relay identity invalidates prior consent');
update atum_private.chatgpt_relays set state='disabled',device_service_id=null,selected_at=null,disabled_at=clock_timestamp();
select is(pg_temp.selection()->>'provider','openrouter','revoked relay cannot receive data');
-- Simulate the monitor being unavailable: enrolled chat/media never invoke it.
create or replace function atum_private.owner_chat_key_policy_attested(p_owner uuid) returns boolean
language plpgsql as $$ begin raise exception 'monitor_unavailable'; end $$;
select is(pg_temp.selection()->'native_protected','true'::jsonb,'unavailable monitor is off enrolled chat hot path');
select is(atum.host_model_selection('46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',repeat('a',64),current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,1,'video')->'native_protected','true'::jsonb,'unavailable monitor is off enrolled vision hot path');
select is(atum_private.host_media_allowed('46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',repeat('a',64),current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,1),false,'private media caller preserves protected-video refusal');

delete from atum.assistants where principal=current_setting('ch.agent')::uuid;
select is(atum_private.agent_runtime_google_refusal(current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid),'not_eligible','removed assistant refuses Google');
select * from finish();
rollback;
