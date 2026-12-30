begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql
select is(atum.chatgpt_carry_status(current_setting('f.owner')::uuid),'no_relay','no relay never requests credentials');
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
 identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
 matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state,created_at,revoked_at)
select '47600000-0000-4000-8000-000000000001',current_setting('f.owner')::uuid,'Synthetic Mac','26.6.2',
 decode(repeat('51',91),'hex'),atum_private.key_id(decode(repeat('51',91),'hex')),
 decode(repeat('52',91),'hex'),atum_private.key_id(decode(repeat('52',91),'hex')),
 '@owner:authority.test','CARRY-MAC','aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,array['terminal'],array['test-controller'],'active',clock_timestamp(),null;
insert into atum_private.chatgpt_relays(owner,device_service_id,revision,state,selected_at)
 values(current_setting('f.owner')::uuid,'47600000-0000-4000-8000-000000000001',1,'enabled',now());
select is(atum.chatgpt_carry_status(current_setting('f.owner')::uuid),'pending','legacy relay needs carry');
select is(atum.chatgpt_carry_commit(current_setting('f.owner')::uuid,
 'v1.'||repeat('a',16)||'.'||repeat('b',22)||'.'||repeat('c',24),1,now()+interval '1 hour',3600),'migrated','first carry commits');
select is(atum.chatgpt_carry_commit(current_setting('f.owner')::uuid,'ignored',1,now()+interval '1 hour',3600),'migrated','repeat carry is no-op');
select is((select revision from atum_private.provider_connections where owner=current_setting('f.owner')::uuid and provider='openai_codex'),1::bigint,'repeat preserves connection revision');
select is(atum.provider_oauth_prepare(current_setting('f.owner')::uuid)->>'state','cached','carried credentials enter G13 mint');
select atum.provider_oauth_disconnect(current_setting('f.owner')::uuid);
select is(atum.chatgpt_carry_status(current_setting('f.owner')::uuid),'migrated','disconnect cannot resurrect legacy credentials');
select is(atum.provider_opencode_borrow(current_setting('f.owner')::uuid)->>'state','disconnected','absent OpenCode reports disconnected');
select ok(not has_function_privilege('authenticated','atum.chatgpt_carry_commit(uuid,text,integer,timestamptz,integer)','EXECUTE'),'client cannot commit custody');
select ok(not has_function_privilege('authenticated','atum.provider_opencode_borrow(uuid)','EXECUTE'),'client cannot retrieve OpenCode secret');
select * from finish();
rollback;
