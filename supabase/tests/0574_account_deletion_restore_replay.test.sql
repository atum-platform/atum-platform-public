begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

create function pg_temp.test_owner() returns uuid language sql as $$
 select current_setting('d2.owner')::uuid
$$;
create function pg_temp.test_request() returns uuid language sql as $$
 select current_setting('d2.request')::uuid
$$;
create function pg_temp.run_step(p_system text,p_event text) returns text language sql as $$
 select atum_private.account_deletion_operator_step(pg_temp.test_request(),p_system,p_event,'d2-restore-test')
$$;
-- Use the original test session for TAP bookkeeping and a distinct login for
-- each SQL action. On error the exception subtransaction restores the login.
create function pg_temp.call_as(p_login name,p_sql text) returns text language plpgsql as $$
begin
 execute format('set local session authorization %I',p_login);
 execute p_sql;
 reset session authorization;
 return 'ok';
exception when others then
 return sqlstate||':'||sqlerrm;
end $$;

select set_config('d2.owner',atum.matrix_resolve_principal_named(
 'https://restore.test','RESTORE-SUB','Private Restore Person')->>'principal',true);
select set_config('d2.other',atum.matrix_resolve_principal_named(
 'https://restore.test','OTHER-SUB','Other Restore Person')->>'principal',true);
select set_config('d2.request',gen_random_uuid()::text,true);
select set_config('d2.legacy',gen_random_uuid()::text,true);
select set_config('d2.other_legacy',gen_random_uuid()::text,true);
select set_config('d2.membership',gen_random_uuid()::text,true);

insert into auth.users(id,instance_id,aud,role,email,email_confirmed_at,raw_app_meta_data,raw_user_meta_data)
values (current_setting('d2.legacy')::uuid,'00000000-0000-0000-0000-000000000000',
 'authenticated','authenticated','restore-deletion@example.test',now(),'{}','{}'),
 (current_setting('d2.other_legacy')::uuid,'00000000-0000-0000-0000-000000000000',
 'authenticated','authenticated','restore-other@example.test',now(),'{}','{}');

insert into atum.account_memberships(id,user_id,email_verified,status)
values(current_setting('d2.membership')::uuid,current_setting('d2.legacy')::uuid,true,'active');
insert into atum.account_memberships(id,user_id,email_verified,status)
 values('56400000-0000-4000-8000-000000000009',current_setting('d2.other_legacy')::uuid,true,'active');
insert into atum_private.account_deletion_legacy_identity_links(issuer,subject,auth_user)
 values('https://restore.test','RESTORE-SUB',current_setting('d2.legacy')::uuid),
       ('https://restore.test','OTHER-SUB',current_setting('d2.other_legacy')::uuid);
update atum_private.group_runtime_settings set creation_enabled=true where singleton;
insert into atum.conversations(id,kind,title)
values('56400000-0000-4000-8000-000000000005','group','Shared restore group');
insert into atum.conversation_participants(conversation_id,participant_type,user_id,display_name,role)
values('56400000-0000-4000-8000-000000000005','user',current_setting('d2.legacy')::uuid,'Departing','owner'),
 ('56400000-0000-4000-8000-000000000005','user',current_setting('d2.other_legacy')::uuid,'Continuing','member');
insert into atum.handle_change_events(subject_id,old_handle,new_handle)
values(current_setting('d2.legacy')::uuid,'private-old','private-new'),
 (current_setting('d2.other_legacy')::uuid,'other-old','other-new');
-- Native test bootstrap supplies an Auth.users stub without GoTrue. Its
-- session fixture uses the same ON DELETE CASCADE as the local Supabase stack.
create table if not exists auth.sessions(id uuid primary key,user_id uuid not null references auth.users(id) on delete cascade);
insert into auth.sessions(id,user_id) values(gen_random_uuid(),current_setting('d2.legacy')::uuid),
 (gen_random_uuid(),current_setting('d2.other_legacy')::uuid);

insert into storage.buckets(id,name) values('d2-fixture','d2-fixture');
insert into storage.buckets(id,name) values('account-pets','account-pets') on conflict do nothing;
insert into storage.objects(id,bucket_id,name,owner)
values(gen_random_uuid(),'d2-fixture','private/file',current_setting('d2.legacy')::uuid),
 (gen_random_uuid(),'d2-fixture','other/file',current_setting('d2.other_legacy')::uuid);

insert into atum_private.account_tool_connections(owner,name,url,state)
values(pg_temp.test_owner(),'private-tool','https://private-tool.test','connected'),
 (current_setting('d2.other')::uuid,'other-tool','https://other-tool.test','connected');
insert into atum_private.work_consents(owner,provider,state,revision,revoked_at)
values(pg_temp.test_owner(),'codex','off',1,now()),(current_setting('d2.other')::uuid,'codex','off',1,now());
insert into atum_private.work_consent_events(owner,provider,kind,revision)
values(pg_temp.test_owner(),'codex','revoke',1),(current_setting('d2.other')::uuid,'codex','revoke',1);
insert into atum_private.drive_mount_tokens(digest,owner,computer,incarnation,host_digest,space_id,created_at,expires_at)
values(repeat('a',64),pg_temp.test_owner(),gen_random_uuid(),gen_random_uuid(),repeat('f',64),'mine',now(),now()+interval '30 minutes'),
 (repeat('b',64),current_setting('d2.other')::uuid,gen_random_uuid(),gen_random_uuid(),repeat('f',64),'other',now()-interval '1 day',now()-interval '23 hours 30 minutes');
insert into atum_private.contact_invitations(id,inviter,request,email_fingerprint,fingerprint_key_version,
 token_digest,locale,expires_at,claimed_by,claimed_at)
values('56400000-0000-4000-8000-000000000001',pg_temp.test_owner(),gen_random_uuid(),
 sha256('private'::bytea),1,repeat('a',64),'en',now()+interval '1 day',null,null),
 ('56400000-0000-4000-8000-000000000002',current_setting('d2.other')::uuid,gen_random_uuid(),
 sha256('other'::bytea),1,repeat('b',64),'en',now()+interval '1 day',pg_temp.test_owner(),now());
insert into atum_private.contact_invitation_outbox(invitation,recipient_ciphertext,token_ciphertext)
values('56400000-0000-4000-8000-000000000001','recipient'::bytea,'token'::bytea),
 ('56400000-0000-4000-8000-000000000002','other-recipient'::bytea,'other-token'::bytea);

insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
 identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,matrix_fingerprint,
 enrollment_epoch,scopes,pinned_controller_keys,state)
select device,owner,name,'15.1',k,atum_private.key_id(k),k,atum_private.key_id(k),
 '@'||name||':restore.test',name,repeat('B',43),1,array['terminal'],array['fixture'],'active'
from (values ('56400000-0000-4000-8000-000000000003'::uuid,pg_temp.test_owner(),'private-device',decode(repeat('01',91),'hex')),
 ('56400000-0000-4000-8000-000000000004'::uuid,current_setting('d2.other')::uuid,'other-device',decode(repeat('02',91),'hex')))
 as d(device,owner,name,k);
insert into atum_private.work_subscription_facts(device_service_id,provider,state,observed_ms)
select device_service_id,'codex','connected',123 from atum_private.device_services
 where owner_principal in (pg_temp.test_owner(),current_setting('d2.other')::uuid);
insert into atum_private.device_service_work_t3_mcp(device_service_id,connect_url,sealed_credential,key_version,expires_at_ms)
select device_service_id,'https://work.test/mcp','v1.'||repeat('A',16)||'.'||repeat('B',22)||'.'||repeat('C',20),1,123
 from atum_private.device_services where owner_principal in (pg_temp.test_owner(),current_setting('d2.other')::uuid);
insert into atum_private.matrix_group_room_policies(owner,room,daily_turns)
values(pg_temp.test_owner(),'!shared-restore:restore.test',1),
 (current_setting('d2.other')::uuid,'!shared-restore:restore.test',2);

-- Persist a content-free erasure obligation outside the older simulated backup.
-- The operator imports it before restoring traffic and independently verifies
-- the external effects through the same request and same state transitions.
select clock_timestamp() as requested,clock_timestamp()+interval '29 days' as deadline,
 array[atum_private.account_deletion_identity_digest('https://restore.test','RESTORE-SUB')] as digests
\gset
select is(atum_private.account_deletion_restore_replay(pg_temp.test_request(),pg_temp.test_owner(),
 :'requested',:'deadline',repeat('e',64),:'digests','https://restore.test','d2-restore-test'),
 'fenced','replay fences a principal restored from before acceptance');
select is(atum_private.account_deletion_restore_replay(pg_temp.test_request(),pg_temp.test_owner(),
 :'requested',:'deadline',repeat('e',64),:'digests','https://restore.test','d2-restore-test'),
 'fenced','replaying before external lock confirmation keeps the same request');
select ok((select state='cancelled' and recipient_ciphertext is null
 from atum_private.contact_invitation_outbox where invitation='56400000-0000-4000-8000-000000000001'),
 'fence cancels queued owner mail and destroys its ciphertext');
select throws_ok($$select atum.contact_invitation_create(pg_temp.test_owner(),gen_random_uuid(),
 sha256('late'::bytea),1,repeat('c',64),'new'::bytea,'token'::bytea,'en')$$,
 '42501','matrix_denied','the existing invitation RPC rejects a fenced owner');
select is(atum.contact_invitation_accept(current_setting('d2.other')::uuid,repeat('a',64))->>'state',
 'unavailable','the continuing owner cannot replay an invitation withdrawn by deletion');
select ok(atum.account_deletion_confirm_lock(pg_temp.test_request(),repeat('e',64)), 'D1 native lock proof gates replay');
select throws_ok($$select pg_temp.run_step('principal','start')$$,'PT409',
 'account_deletion_principal_runs_last','restored receipt cannot skip unfinished steps');
select pg_temp.run_step('turns_and_cloud','start');
select throws_ok($$select pg_temp.run_step('turns_and_cloud','verified')$$,'PT409',
 'account_deletion_shutdown_unverified','a manual state transition cannot bypass verified shutdown');
select atum_private.account_deletion_operator_prepare(pg_temp.test_request(),'d2-restore-test');
select atum_private.account_deletion_operator_shutdown(pg_temp.test_request(),'d2-restore-test','[]',
 '{"drained":true,"stopped":true,"credentialsRevoked":true,"storageFenced":true,"workspaceReconciled":true}');
select atum_private.account_deletion_operator_retire(pg_temp.test_request(),'d2-restore-test');
select atum_private.account_deletion_operator_group(pg_temp.test_request(),'d2-restore-test',
 '!shared-restore:restore.test',current_setting('d2.other')::uuid,true);
select is((select daily_turns from atum_private.matrix_group_room_policies
 where owner=current_setting('d2.other')::uuid and room='!shared-restore:restore.test'),2,
 'verified group handover preserves an existing policy for the continuing owner');
select pg_temp.run_step(system,'start') from atum_private.account_deletion_steps
 where request=pg_temp.test_request() and system not in ('turns_and_cloud','principal');
select pg_temp.run_step('turns_and_cloud','verified');
select pg_temp.run_step('apps_and_agents','verified');
select throws_ok($$select pg_temp.run_step('commerce','verified')$$,'PT409',
 'account_deletion_commerce_d4_required','S6 needs an explicit empty-commerce verification');
select atum_private.account_deletion_operator_step(pg_temp.test_request(),'commerce','verified',
 'd2-restore-test','commerce_empty_verified');
select throws_ok($$select pg_temp.run_step('apple_and_google','verified')$$,'PT409',
 'account_deletion_provider_revocation_unverified','S7 needs an explicit Apple outcome');
insert into atum_private.account_deletion_apple_revocation(request,encrypted_token)
 values(pg_temp.test_request(),'synthetic-ciphertext');
select throws_ok($$select atum_private.account_deletion_operator_step(pg_temp.test_request(),
 'apple_and_google','verified','d2-restore-test','apple_revoked')$$,'PT409',
 'account_deletion_provider_revocation_unverified','S7 cannot finish with an Apple token held');
do $$ begin
 if to_regclass('atum_private.apple_account_tokens') is not null then
   insert into atum_private.apple_account_tokens(environment,owner) values('production',pg_temp.test_owner());
 end if;
end $$;
update atum_private.account_deletion_apple_revocation set encrypted_token=null,outcome='apple_not_linked'
 where request=pg_temp.test_request();
update atum_private.account_deletion_requests set apple_code_presented=true where id=pg_temp.test_request();
select throws_ok($$select atum_private.account_deletion_operator_step(pg_temp.test_request(),
 'apple_and_google','verified','d2-restore-test','apple_not_linked')$$,'PT409',
 'account_deletion_provider_revocation_unverified','S7 cannot attest no Apple link when the request supplied a code');
update atum_private.account_deletion_requests set apple_code_presented=false where id=pg_temp.test_request();
select case when to_regclass('atum_private.apple_account_tokens') is null then skip('Apple token migration is held',1)
 else throws_ok($$select atum_private.account_deletion_operator_step(pg_temp.test_request(),
 'apple_and_google','verified','d2-restore-test','apple_not_linked')$$,'PT409',
 'account_deletion_provider_revocation_unverified','S7 cannot attest no Apple link with a live account token') end;
update atum_private.account_deletion_apple_revocation set encrypted_token=null,outcome='apple_revoked'
 where request=pg_temp.test_request();
insert into atum_private.google_connections(owner,revision,state,refresh_ciphertext,key_version,scopes,connected_at)
 values(pg_temp.test_owner(),1,'ready','v1.'||repeat('A',16)||'.'||repeat('B',22)||'.'||repeat('C',25),1,
 array['openid','https://www.googleapis.com/auth/userinfo.email','https://www.googleapis.com/auth/gmail.readonly',
 'https://www.googleapis.com/auth/gmail.send','https://www.googleapis.com/auth/calendar.calendarlist.readonly',
 'https://www.googleapis.com/auth/calendar.events','https://www.googleapis.com/auth/drive.readonly',
 'https://www.googleapis.com/auth/gmail.modify','https://www.googleapis.com/auth/calendar',
 'https://www.googleapis.com/auth/drive','https://www.googleapis.com/auth/contacts.readonly',
 'https://www.googleapis.com/auth/spreadsheets','https://www.googleapis.com/auth/documents'],clock_timestamp());
select throws_ok($$select atum_private.account_deletion_operator_step(pg_temp.test_request(),
 'apple_and_google','verified','d2-restore-test','apple_revoked')$$,'PT409',
 'account_deletion_provider_revocation_unverified','S7 cannot finish with a Google grant held');
select set_config('d2.google_operation',atum_private.account_deletion_operator_google(
 pg_temp.test_request(),'d2-restore-test')->>'operationId',true);
select is(atum_private.account_deletion_operator_google(pg_temp.test_request(),'d2-restore-test',
 current_setting('d2.google_operation')::uuid,'unknown')->>'state','attention',
 'installed disconnect authority preserves the credential on an uncertain revoke');
select is(atum_private.account_deletion_operator_google(pg_temp.test_request(),'d2-restore-test',
 current_setting('d2.google_operation')::uuid,'confirmed')->>'state','disconnected',
 'installed disconnect authority releases the grant after confirmed revoke');
select atum_private.account_deletion_operator_step(pg_temp.test_request(),'apple_and_google','verified',
 'd2-restore-test','apple_revoked');
select throws_ok($$select atum_private.account_deletion_operator_external_scope(pg_temp.test_request(),'storage')$$,
 'PT409','account_deletion_legacy_binding_unverified','S5 cannot inventory Storage before a legacy review');
-- Provider readback is covered by the SQL-backed runner proof. This fixture
-- supplies the scope records for the FK-ordered eraser tests.
insert into atum_private.account_deletion_external_readback_scope(request,system,scope)
 select request,system,'{}'::jsonb from atum_private.account_deletion_steps
 where request=pg_temp.test_request() and system in ('drive','knowledge','storage','matrix','telemetry');
select atum_private.account_deletion_operator_step(pg_temp.test_request(),system,'verified',
 'd2-restore-test','external_readback') from atum_private.account_deletion_external_readback_scope
 where request=pg_temp.test_request();
select pg_temp.run_step('principal','start');
select throws_ok($$select pg_temp.run_step('principal','verified')$$,'PT409',
 'account_deletion_legacy_binding_unverified','S10 requires a positive or negative legacy identity check');
select format('select atum_private.account_deletion_attest_legacy(%L,%L,%L,%L,%L)',
 pg_temp.test_request(),pg_temp.test_owner(),current_setting('d2.legacy'),current_setting('d2.membership'),
 repeat('f',64)) as attest,
 format('select atum_private.account_deletion_operator_legacy(%L,%L,%L,%L)',
 pg_temp.test_request(),'d2-restore-test',current_setting('d2.legacy'),current_setting('d2.membership')) as approve,
 format('insert into atum_private.account_deletion_legacy_bindings(request,principal,evidence_digest,verified_by)
 values(%L,%L,%L,%L)',pg_temp.test_request(),pg_temp.test_owner(),repeat('f',64),'account_deletion_verifier') as direct_insert
\gset
select is(pg_temp.call_as('account_deletion_verifier',format(
 'select atum_private.account_deletion_attest_legacy(%L,%L,%L,%L,%L)',pg_temp.test_request(),
 pg_temp.test_owner(),current_setting('d2.other_legacy'),'56400000-0000-4000-8000-000000000009',repeat('f',64))),
 'PT409:account_deletion_legacy_principal_link_unverified','verifier refuses another principal''s valid Auth pair');
select is(pg_temp.call_as('account_deletion_verifier',format(
 'select atum_private.account_deletion_attest_legacy(%L,%L,null,null,%L)',
 pg_temp.test_request(),pg_temp.test_owner(),repeat('f',64))),
 'PT409:account_deletion_legacy_principal_link_unverified','verifier cannot attest absence for a linked identity');
select is(pg_temp.call_as('account_deletion_verifier',format(
 'select atum_private.account_deletion_attest_legacy(%L,%L,%L,%L,%L)',pg_temp.test_request(),
 pg_temp.test_owner(),current_setting('d2.legacy'),current_setting('d2.membership'),'bad-digest')),
 '22023:account_deletion_legacy_evidence_invalid','verifier requires a well-formed evidence digest');
select is(pg_temp.call_as('account_deletion_verifier',:'direct_insert'),
 '42501:permission denied for table account_deletion_legacy_bindings','verifier cannot directly insert a binding');
select throws_ok(:'direct_insert','42501','account_deletion_legacy_verifier_denied',
 'owner cannot forge verifier attribution with a direct insert');
select is(pg_temp.call_as('account_deletion_runner',:'attest'),
 '42501:permission denied for function account_deletion_attest_legacy','runner cannot attest a legacy binding');
select is(pg_temp.call_as('account_deletion_operator',:'attest'),
 '42501:permission denied for function account_deletion_attest_legacy','operator cannot attest a legacy binding');
select is(pg_temp.call_as('account_deletion_verifier',:'attest'),'ok','verifier attests the linked pair');
select is(pg_temp.call_as('account_deletion_verifier',:'attest'),'ok','verifier can retry the exact attestation');
select is((select verified_by::text from atum_private.account_deletion_legacy_bindings where request=pg_temp.test_request()),
 'account_deletion_verifier','binding stores the authenticated verifier login');
select throws_ok($$update atum_private.account_deletion_legacy_bindings
 set verified_by='account_deletion_runner' where request=pg_temp.test_request()$$,
 '42501','account_deletion_legacy_verifier_denied','owner cannot rewrite verifier attribution');
grant account_deletion_operator to account_deletion_verifier;
select is(pg_temp.call_as('account_deletion_verifier',:'approve'),
 'PT409:account_deletion_legacy_binding_unverified','the same login cannot verify and approve even with both grants');
revoke account_deletion_operator from account_deletion_verifier;
select is(pg_temp.call_as('account_deletion_operator',:'approve'),'ok','separate operator approves and suspends the linked membership');
select is(pg_temp.call_as('account_deletion_runner',
 'select * from atum_private.account_deletion_requests'),
 '42501:permission denied for table account_deletion_requests','runner cannot read request secrets from the source table');
select is(pg_temp.call_as('account_deletion_runner',format(
 'select * from atum_private.account_deletion_runner_read(%L)',pg_temp.test_request())),
 'ok','runner can read the projected request state');
select is(pg_temp.call_as('account_deletion_runner','select * from atum_private.account_deletion_runner_metrics()'),
 'ok','runner can read projected metrics');
select is(pg_temp.call_as('account_deletion_runner',format(
 'select atum_private.account_deletion_runner_step(%L,%L,%L,%L,null)',
 pg_temp.test_request(),'commerce','start','d2-restore-test')),
 '42501:account_deletion_runner_step_denied','runner cannot advance operator-only steps');
update atum_private.account_deletion_steps set state='running'
 where request=pg_temp.test_request() and system='storage';
select is(atum_private.account_deletion_operator_external_scope(pg_temp.test_request(),'storage')->>'legacyAuthId',
 current_setting('d2.legacy'),'S5 stores the approved legacy UUID in its Storage scope');
select atum_private.account_deletion_operator_step(pg_temp.test_request(),'storage','verified',
 'd2-restore-test','external_readback');
select throws_ok($$select pg_temp.run_step('principal','verified')$$,'PT409',
 'account_deletion_legacy_storage_not_empty','Storage ownership blocks Auth removal before object cleanup');
-- The disposable fixture plays back the Storage API's successful delete.
-- Newer Storage schemas guard direct deletes with storage.protect_delete();
-- the Storage API sets this flag for its own delete, which the fixture plays back.
set local storage.allow_delete_query='true';
delete from storage.objects where owner=current_setting('d2.legacy')::uuid;
set local storage.allow_delete_query='false';
select is(pg_temp.run_step('principal','verified'),'done','replay completes after verification and FK-ordered erasure');
select ok(not exists(select 1 from auth.users where id=current_setting('d2.legacy')::uuid)
 and exists(select 1 from auth.users where id=current_setting('d2.other_legacy')::uuid)
 and not exists(select 1 from auth.sessions where user_id=current_setting('d2.legacy')::uuid)
 and exists(select 1 from auth.sessions where user_id=current_setting('d2.other_legacy')::uuid)
 and exists(select 1 from atum.account_memberships
   where id=current_setting('d2.membership')::uuid and user_id is null and status='deleted')
 and exists(select 1 from storage.objects where owner=current_setting('d2.other_legacy')::uuid)
 and exists(select 1 from atum.handle_change_events where subject_id=current_setting('d2.other_legacy')::uuid),
 'only the linked legacy identity is retired; its restrictive FK and the other user survive correctly');
select ok(exists(select 1 from atum.conversation_participants p
 join atum.conversations c on c.id=p.conversation_id
 where c.id='56400000-0000-4000-8000-000000000005' and c.retired_at is null
   and p.user_id=current_setting('d2.other_legacy')::uuid and p.role='owner' and p.left_at is null),
 'the legacy lifecycle transfers the shared group to its continuing user');
select ok(not exists(select 1 from atum_private.account_tool_connections where owner=pg_temp.test_owner())
 and exists(select 1 from atum_private.account_tool_connections where owner=current_setting('d2.other')::uuid)
 and not exists(select 1 from atum_private.work_consents where owner=pg_temp.test_owner())
 and exists(select 1 from atum_private.work_consents where owner=current_setting('d2.other')::uuid)
 and not exists(select 1 from atum_private.work_consent_events where owner=pg_temp.test_owner())
 and exists(select 1 from atum_private.work_consent_events where owner=current_setting('d2.other')::uuid),
 'connections, C5 consent and event erasure stay scoped to the departing owner');
select ok(not exists(select 1 from atum_private.drive_mount_tokens where digest=repeat('a',64))
 and exists(select 1 from atum_private.drive_mount_tokens where digest=repeat('b',64)),
 'Drive mount erasure preserves the other owner, even an expired token');
select ok(not exists(select 1 from atum_private.contact_invitation_outbox where invitation='56400000-0000-4000-8000-000000000001')
 and exists(select 1 from atum_private.contact_invitation_outbox where invitation='56400000-0000-4000-8000-000000000002')
 and exists(select 1 from atum_private.contact_invitations where id='56400000-0000-4000-8000-000000000002'
   and claimed_by is null and claimed_at is null and terminal_at is not null),
 'S10 erases the personal invite and unlinks the departing claimer on the other actor invitation');
select ok(not exists(select 1 from atum_private.work_subscription_facts where device_service_id='56400000-0000-4000-8000-000000000003')
 and exists(select 1 from atum_private.work_subscription_facts where device_service_id='56400000-0000-4000-8000-000000000004')
 and not exists(select 1 from atum_private.device_service_work_t3_mcp where device_service_id='56400000-0000-4000-8000-000000000003')
 and exists(select 1 from atum_private.device_service_work_t3_mcp where device_service_id='56400000-0000-4000-8000-000000000004')
 and exists(select 1 from atum_private.device_services where device_service_id='56400000-0000-4000-8000-000000000003'
   and state='revoked' and display_name='Deleted device')
 and exists(select 1 from atum_private.device_services where device_service_id='56400000-0000-4000-8000-000000000004'
   and state='active' and display_name='other-device'),
 'S10 erases Work enrollment and credential data only for the departing device');
select is(atum_private.account_deletion_restore_replay(pg_temp.test_request(),pg_temp.test_owner(),
 :'requested',:'deadline',repeat('e',64),:'digests','https://restore.test','d2-restore-test'),
 'external_replay_required','erased SQL snapshot queues fresh provider verification');
select is((select count(*) from atum_private.account_deletion_steps
 where request=pg_temp.test_request() and state='pending'),6::bigint,
 'restore reopens all five external stores and the final completion gate');
select pg_temp.run_step(system,'start') from atum_private.account_deletion_steps
 where request=pg_temp.test_request() and state='pending' and system<>'principal';
select atum_private.account_deletion_operator_external_scope(pg_temp.test_request(),'storage');
select atum_private.account_deletion_operator_step(pg_temp.test_request(),system,'verified',
 'd2-restore-test','external_readback') from atum_private.account_deletion_external_readback_scope
 where request=pg_temp.test_request();
select pg_temp.run_step('principal','start');
insert into storage.objects(id,bucket_id,name)
 values(gen_random_uuid(),'account-pets',current_setting('d2.legacy')||'/restored.json');
select throws_ok($$select pg_temp.run_step('principal','verified')$$,'PT409',
 'account_deletion_storage_objects_remaining','S10 replay rechecks legacy paths using the retained Storage scope');
set local storage.allow_delete_query='true';
delete from storage.objects where bucket_id='account-pets' and name=current_setting('d2.legacy')||'/restored.json';
set local storage.allow_delete_query='false';
select is(pg_temp.run_step('principal','verified'),'done','S10 replay completes after the legacy path is clear');
select is(atum.account_deletion_progress(pg_temp.test_request())->>'tokenHash',repeat('e',64),'original signed-out receipt survives');
select is((select cardinality(identity_digests) from atum_private.account_deletion_restore_manifest()
  where request=pg_temp.test_request()),1,'restore manifest retains only the fingerprint of the erased sign-in');
set constraints all immediate;
select * from finish();
rollback;
