-- Browser import slice 1: primary-agent binding, signed admission, replay, removal and erase.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

create function pg_temp.unb64u(t text) returns bytea language sql immutable as $fn$
  select decode(translate(t,'-_','+/')||repeat('=',(4-length(t)%4)%4),'base64')
$fn$;

select set_config('k.identity','MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEn7MS_Ta1NcBesRiLAERvMa8mF_C4HIXDTWMQNKoAG53QotMH0l6fM9PMoM3sLL9Fss8ZWenswDiW5Fod98NpNg',true);
select set_config('k.approval','MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEzQA1jzcQW-YCPTcj-Z8_Jl0nUInMgICzWUqAudHJQ70kwSRyJu8CrB760jBeO10g_h2M4NNBV3kr-Km2RkhBtQ',true);
select set_config('k.controller','MCowBQYDK2VwAyEAnrQg2n17oVay5fm66qtS9evHUu664MYQ6tZNNndIgIY',true);
select set_config('b.controller','28300000-0000-4000-8000-000000000001',true);
select set_config('b.computer','28300000-0000-4000-8000-000000000002',true);
select set_config('b.device','28300000-0000-4000-8000-000000000003',true);
select set_config('b.now_ms',floor(extract(epoch from clock_timestamp())*1000)::bigint::text,true);

select set_config('b.owner',atum.matrix_resolve_principal('https://browser-import.test/','owner')->>'principal',true);
select set_config('b.other_owner',atum.matrix_resolve_principal('https://browser-import.test/','other')->>'principal',true);
select set_config('b.agent',atum.matrix_assign_agent(current_setting('b.owner')::uuid,'https://browser-import.test/',
  'main-agent','@main-agent:browser-import.test')::text,true);
select atum.matrix_human_user_record(current_setting('b.owner')::uuid,'https://browser-import.test/',
  'owner','@owner:browser-import.test');
update atum.assistants set is_default=true,status='active'
  where owner_principal=current_setting('b.owner')::uuid and principal=current_setting('b.agent')::uuid;

insert into atum_private.cloud_controllers(id,capacity) values(current_setting('b.controller')::uuid,4);
insert into atum_private.cloud_controller_credentials(controller,digest)
  values(current_setting('b.controller')::uuid,repeat('d',64));
insert into atum_private.cloud_controller_signing_keys(key_id,controller,public_key,state)
  values(atum_private.key_id(pg_temp.unb64u(current_setting('k.controller'))),current_setting('b.controller')::uuid,
    pg_temp.unb64u(current_setting('k.controller')),'active');

insert into atum.matrix_executors(id,owner,agent,kind,device,operation_id,state,expires_at)
  values(current_setting('b.computer')::uuid,current_setting('b.owner')::uuid,current_setting('b.agent')::uuid,
    'cloud','ATUM_BROWSER_IMPORT',gen_random_uuid(),'active',clock_timestamp()+interval '1 hour');
insert into atum_private.cloud_enrollments(owner,agent,kind,executor,controller,request_id,request_hash,
    disclosure_version,state,trust)
  values(current_setting('b.owner')::uuid,current_setting('b.agent')::uuid,'cloud',current_setting('b.computer')::uuid,
    current_setting('b.controller')::uuid,gen_random_uuid(),repeat('a',64),1,'active','trusted');

insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
    identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
    matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state)
  values(current_setting('b.device')::uuid,current_setting('b.owner')::uuid,'Owner Mac','26.6.2',
    pg_temp.unb64u(current_setting('k.identity')),atum_private.key_id(pg_temp.unb64u(current_setting('k.identity'))),
    pg_temp.unb64u(current_setting('k.approval')),atum_private.key_id(pg_temp.unb64u(current_setting('k.approval'))),
    '@owner:browser-import.test','OWNER-MAC','aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,
    array['computer'],array[atum_private.key_id(pg_temp.unb64u(current_setting('k.controller')))],'active');

create function pg_temp.recipient_record(p_epoch bigint,p_sequence bigint) returns jsonb language sql as $fn$
  select jsonb_build_object(
    'meta',jsonb_build_object('requestId',gen_random_uuid(),'commandId',gen_random_uuid(),'signer','platform_controller',
      'signerKeyId',atum_private.key_id(pg_temp.unb64u(current_setting('k.controller'))),'sequence',p_sequence,
      'issuedAt',current_setting('b.now_ms')::bigint-1000,'expiresAt',current_setting('b.now_ms')::bigint+15000,
      'nonce',repeat('C',43),'signature',repeat('B',86)),
    'binding',jsonb_build_object('ownerUserId','@owner:browser-import.test','agentPrincipal',current_setting('b.agent'),
      'computerId',current_setting('b.computer')),
    'attachmentEpoch',p_epoch,
    'hpkeKeyId',atum_private.b64u(extensions.digest(decode(repeat('44',32),'hex'),'sha256')),
    'hpkePublicKey',atum_private.b64u(decode(repeat('44',32),'hex')),
    'kem','DHKEM_X25519_HKDF_SHA256','publishedAt',current_setting('b.now_ms')::bigint,'pinning','computer_attachment_epoch')
$fn$;

select is(atum.browser_import_recipient_publish(current_setting('b.controller')::uuid,repeat('d',64),
  current_setting('b.computer')::uuid,pg_temp.recipient_record(7,1),true)->>'attachmentEpoch','7',
  'the authenticated controller publishes one attachment-epoch-bound recipient key');
select throws_ok(format('select atum.browser_import_recipient_publish(%L::uuid,%L,%L::uuid,%L::jsonb,true)',
  current_setting('b.controller'),repeat('d',64),current_setting('b.computer'),
  jsonb_set(jsonb_set(pg_temp.recipient_record(7,2),'{hpkePublicKey}',to_jsonb(atum_private.b64u(decode(repeat('55',32),'hex')))),
    '{hpkeKeyId}',to_jsonb(atum_private.b64u(extensions.digest(decode(repeat('55',32),'hex'),'sha256'))))),
  'PT409',null,'a different recipient key within the same attachment epoch is refused');
select is(atum.browser_import_primary_computer(current_setting('b.owner')::uuid,current_setting('b.agent')::uuid),
  jsonb_build_object('computerId',current_setting('b.computer')::uuid,'attachmentEpoch',7),
  'the owner reads the current primary agent computer without selecting an agent in the flow');
select is(atum.browser_import_primary_computer(current_setting('b.other_owner')::uuid,current_setting('b.agent')::uuid),null,
  'another owner cannot discover the computer');
select is(atum.browser_import_recipient_publish_context(current_setting('b.controller')::uuid,repeat('d',64),
  current_setting('b.computer')::uuid,atum_private.key_id(pg_temp.unb64u(current_setting('k.controller'))))->>'computerId',
  current_setting('b.computer'),'recipient publication context is bound to the live trusted enrollment');

create function pg_temp.read_request(p_command uuid default '28300000-0000-4000-8000-000000000090') returns jsonb language sql as $fn$
  select jsonb_build_object('meta',jsonb_build_object('requestId',gen_random_uuid(),'commandId',p_command,'signer','owner_client',
      'signerKeyId',atum_private.key_id(pg_temp.unb64u(current_setting('k.identity'))),'sequence',1,
      'issuedAt',current_setting('b.now_ms')::bigint-1000,'expiresAt',current_setting('b.now_ms')::bigint+15000,
      'nonce',repeat('R',43),'signature',repeat('B',86)),
    'ownerUserId','@owner:browser-import.test','computerId',current_setting('b.computer'),'attachmentEpoch',7)
$fn$;
select is(atum.browser_import_recipient_read_context(current_setting('b.owner')::uuid,current_setting('b.agent')::uuid,
  pg_temp.read_request())->>'signerKeyId',atum_private.key_id(pg_temp.unb64u(current_setting('k.identity'))),
  'recipient read context exposes only the enrolled active identity key');
select is(atum.browser_import_recipient_read(current_setting('b.owner')::uuid,current_setting('b.agent')::uuid,
  pg_temp.read_request(),true)->>'hpkeKeyId',atum_private.b64u(extensions.digest(decode(repeat('44',32),'hex'),'sha256')),
  'recipient read records freshness and returns the controller-signed key');

create function pg_temp.transfer(p_import uuid,p_owner_user text default '@owner:browser-import.test',
  p_agent uuid default null,p_epoch bigint default 7,p_created bigint default null,p_expires bigint default null,
  p_hpke_key text default null) returns jsonb language sql as $fn$
  select jsonb_build_object(
    'envelope',jsonb_build_object(
      'authenticatedData',jsonb_build_object('ownerUserId',p_owner_user,
        'selectedAgents',jsonb_build_array(jsonb_build_object('agentPrincipal',coalesce(p_agent,current_setting('b.agent')::uuid),'profileIsolation','separate')),
        'recipientBasis','primary_default','computerId',current_setting('b.computer')::uuid,'attachmentEpoch',p_epoch,
        'sitesDigest',repeat('S',43),'siteCount',4,'importId',p_import,
        'expiresAt',t.expires,'createdAt',t.created,
        'hpkeKeyId',coalesce(p_hpke_key,atum_private.b64u(extensions.digest(decode(repeat('44',32),'hex'),'sha256'))),
        'contentType','playwright_storage_state_cookies_only','plaintextEncoding','RFC8785_JCS_UTF8'),
      'admissionDigest',repeat('1',64),'ciphertextDigest',repeat('2',64),
      'recipient',jsonb_build_object('computerId',current_setting('b.computer')::uuid,'attachmentEpoch',p_epoch),
      'signer',jsonb_build_object('deviceServiceId',current_setting('b.device')::uuid,
        'approvalKeyId',atum_private.key_id(pg_temp.unb64u(current_setting('k.approval')))),
      'signatureAlgorithm','ECDSA_P256_SHA256_P1363','signature',repeat('B',86),
      'hpke',jsonb_build_object('mode','base','info','atum.browser-import/v1','aadEncoding','RFC8785_JCS_UTF8',
        'kem','DHKEM_X25519_HKDF_SHA256','kdf','HKDF_SHA256','aead','AES_256_GCM',
        'encapsulatedKey',repeat('A',43),'ciphertext',repeat('B',86)),'relayAccess','ciphertext_only'),
    'admission',jsonb_build_object('importId',p_import,'ownerUserId',p_owner_user,'approvedBy',p_owner_user,
      'approvedAt',t.created-1000,
      'source',jsonb_build_object('browser','chrome','profileOrdinal',1),
      'sitesDigest',repeat('S',43),'siteCount',4,'skippedSiteCount',1,
      'selectedAgents',jsonb_build_array(jsonb_build_object('agentPrincipal',coalesce(p_agent,current_setting('b.agent')::uuid),'profileIsolation','separate')),
      'recipientBasis','primary_default','recipient',jsonb_build_object('computerId',current_setting('b.computer')::uuid,'attachmentEpoch',p_epoch),
      'expiresAt',t.expires,'consent','explicit_owner_approval'))
  from (select coalesce(p_created,floor(extract(epoch from clock_timestamp())*1000)::bigint) created,
    coalesce(p_expires,floor(extract(epoch from clock_timestamp())*1000)::bigint+600000) expires) t
$fn$;

create function pg_temp.admit(p_transfer jsonb,p_valid boolean default true) returns jsonb language sql as $fn$
  select atum.browser_import_transfer_admit(current_setting('b.owner')::uuid,current_setting('b.agent')::uuid,
    p_transfer->'envelope',p_transfer->'admission',p_valid)
$fn$;

select set_config('b.import1','28300000-0000-4000-8000-000000000101',true);
select is(atum.browser_import_transfer_context(current_setting('b.owner')::uuid,current_setting('b.agent')::uuid,
  current_setting('b.device')::uuid,atum_private.key_id(pg_temp.unb64u(current_setting('k.approval'))),
  current_setting('b.import1')::uuid)->>'currentAttachmentEpoch','7',
  'transfer context reads current server trust state before Shell admission');
select is(pg_temp.admit(pg_temp.transfer('28300000-0000-4000-8000-000000000100',
  p_hpke_key=>repeat('W',43)))->>'reason','wrong_recipient',
  'an AAD HPKE key that differs from the published recipient key is refused');
select is(pg_temp.admit(pg_temp.transfer(current_setting('b.import1')::uuid))->>'outcome','accepted',
  'a current owner-signed transfer is admitted');
select ok((select admitted_at<=clock_timestamp() and state='sealed' from atum_private.browser_import_admissions
  where import_id=current_setting('b.import1')::uuid),'admission ordering is server time and the sealed state is durable');
select ok((select payload->>'operation'='load' and payload::text !~ 'gmail[.]com|github[.]com'
  from atum_private.browser_import_commands where subject_id=current_setting('b.import1')::uuid),
  'the delivery command contains ciphertext facts and no site names or plaintext');
select is(pg_temp.admit(pg_temp.transfer(current_setting('b.import1')::uuid))->>'reason','replayed_import_id',
  'importId replay is refused');

select is(pg_temp.admit(pg_temp.transfer('28300000-0000-4000-8000-000000000102'),false)->>'reason','forged_sender',
  'a forged approval-key signature verdict is refused');
update atum_private.device_services set state='revoked',revoked_at=clock_timestamp()
  where device_service_id=current_setting('b.device')::uuid;
select is(pg_temp.admit(pg_temp.transfer('28300000-0000-4000-8000-000000000103'))->>'reason','revoked_signer',
  'a revoked approval-key signer is refused');
update atum_private.device_services set state='active',revoked_at=null
  where device_service_id=current_setting('b.device')::uuid;
select is(pg_temp.admit(pg_temp.transfer('28300000-0000-4000-8000-000000000104','@attacker:browser-import.test'))->>'reason','wrong_owner',
  'a transfer naming the wrong owner is refused');
select is(pg_temp.admit(pg_temp.transfer('28300000-0000-4000-8000-000000000105','@owner:browser-import.test',
  '28300000-0000-4000-8000-000000000999'))->>'reason','wrong_agent',
  'a transfer naming a non-primary agent is refused');

create function pg_temp.take_commands() returns jsonb language sql as $fn$
  select atum.browser_import_command_take(current_setting('b.controller')::uuid,repeat('d',64),
    current_setting('b.computer')::uuid,16)
$fn$;
create function pg_temp.complete_command(p_command uuid,p_lease uuid,p_result jsonb) returns jsonb language sql as $fn$
  select atum.browser_import_command_complete(current_setting('b.controller')::uuid,repeat('d',64),
    current_setting('b.computer')::uuid,jsonb_build_object('operation','complete','commandId',p_command,
      'leaseToken',p_lease,'result',p_result))
$fn$;
create function pg_temp.ack(p_kind text,p_subject uuid,p_sequence bigint,p_epoch bigint default null,
  p_scope jsonb default jsonb_build_object('kind','all')) returns jsonb language sql as $fn$
  select atum.browser_import_ack_commit(current_setting('b.owner')::uuid,current_setting('b.agent')::uuid,p_kind,
    case when p_kind='removal' then jsonb_build_object(
      'meta',jsonb_build_object('deviceServiceId',current_setting('b.device'),'signer','device_identity',
        'signerKeyId',atum_private.key_id(pg_temp.unb64u(current_setting('k.identity'))),'sequence',p_sequence,
        'issuedAt',current_setting('b.now_ms')::bigint-1000,'expiresAt',current_setting('b.now_ms')::bigint+15000,
        'nonce',repeat('A',43),'signature',repeat('B',86)),
      'removalId',p_subject,'deviceId',current_setting('b.device'),'acknowledgedAt',current_setting('b.now_ms')::bigint,
      'scope',p_scope,'valuesRecorded',false)
    else jsonb_build_object(
      'meta',jsonb_build_object('deviceServiceId',current_setting('b.device'),'signer','device_identity',
        'signerKeyId',atum_private.key_id(pg_temp.unb64u(current_setting('k.identity'))),'sequence',p_sequence,
        'issuedAt',current_setting('b.now_ms')::bigint-1000,'expiresAt',current_setting('b.now_ms')::bigint+15000,
        'nonce',repeat('E',43),'signature',repeat('B',86)),
      'erasureId',p_subject,'deviceId',current_setting('b.device'),'eraseEpoch',p_epoch,
      'acknowledgedAt',current_setting('b.now_ms')::bigint,'erasedScopes',jsonb_build_array('mac_scratch'),'valuesRecorded',false)
    end,true)
$fn$;

select set_config('b.take1',pg_temp.take_commands()::text,true);
select is((current_setting('b.take1')::jsonb#>>'{commands,0,attemptCount}'),'1',
  'command take creates the first long lease and exposes its attempt count');
select is((select state from atum_private.browser_import_admissions where import_id=current_setting('b.import1')::uuid),'loading',
  'taking a load durably changes the admission to loading');
select ok((current_setting('b.take1')::jsonb#>>'{commands,0,payload,trusted,now}')::bigint>=current_setting('b.now_ms')::bigint
  and current_setting('b.take1')::jsonb#>'{commands,0,payload,trusted,currentRemovedSites}'='[]'::jsonb,
  'take refreshes server trust time and the current removed-site state');
select set_config('b.cmd1',current_setting('b.take1')::jsonb#>>'{commands,0,commandId}',true);
select set_config('b.lease1',current_setting('b.take1')::jsonb#>>'{commands,0,leaseToken}',true);
select is(pg_temp.complete_command(current_setting('b.cmd1')::uuid,current_setting('b.lease1')::uuid,
  jsonb_build_object('importId',current_setting('b.import1'),'binding',jsonb_build_object(
      'ownerUserId','@owner:browser-import.test','agentPrincipal',current_setting('b.agent'),'computerId',current_setting('b.computer')),
    'attachmentEpoch',7,'outcome','loaded','counts',jsonb_build_object('siteCount',4,'cookieCount',5,'originCount',0),
    'loadedAt',current_setting('b.now_ms')::bigint,'valuesRecorded',false))->>'state','complete',
  'a strictly shaped bounded load result completes and purges the ciphertext payload');
select ok((select state='delivered' from atum_private.browser_import_admissions where import_id=current_setting('b.import1')::uuid)
  and (select payload is null from atum_private.browser_import_commands where command_id=current_setting('b.cmd1')::uuid),
  'load completion records only bounded counts and purges its payload');

select set_config('b.removal','28300000-0000-4000-8000-000000000201',true);
select is(atum.browser_session_removal_request(current_setting('b.owner')::uuid,current_setting('b.agent')::uuid,
  jsonb_build_object('removalId',current_setting('b.removal'),'expectedAttachmentEpoch',7,
    'scope',jsonb_build_object('kind','all')))->>'outcome','queued','remove-all commits a tombstone before delivery');
select is(pg_temp.admit(pg_temp.transfer('28300000-0000-4000-8000-000000000106',
    p_created=>current_setting('b.now_ms')::bigint-5000,p_expires=>current_setting('b.now_ms')::bigint+600000))->>'reason',
  'removed_after_seal','a removal committed between signed creation and upload refuses the transfer');
select is(atum.browser_import_ack_context(current_setting('b.owner')::uuid,current_setting('b.agent')::uuid,'removal',
  current_setting('b.removal')::uuid,current_setting('b.device')::uuid)->>'pending','true',
  'ack context exposes the exact pending removal without mutating it');
select is(pg_temp.ack('removal',current_setting('b.removal')::uuid,4,p_scope=>jsonb_build_object('kind','sites',
    'sitesDigest',repeat('S',43),'siteCount',1))->>'reason','scope_mismatch',
  'ack commit validates the exact removal scope before advancing its sequence floor');
select ok(not exists(select 1 from atum_private.browser_import_ack_sequence_floors
    where device_service_id=current_setting('b.device')::uuid)
  and exists(select 1 from atum_private.browser_import_pending_acks where kind='removal'
    and subject_id=current_setting('b.removal')::uuid and device_service_id=current_setting('b.device')::uuid),
  'a refused acknowledgement leaves both the floor and pending row unchanged');
select is(pg_temp.ack('removal',current_setting('b.removal')::uuid,4)->>'state','queued',
  'a Mac acknowledgement before the computer receipt does not complete the removal');
select ok((select receipt is null and computer_completed_at is null from atum_private.browser_session_removals
  where removal_id=current_setting('b.removal')::uuid),'no removal receipt is fabricated before computer completion');

select set_config('b.take_removal',pg_temp.take_commands()::text,true);
select is(pg_temp.complete_command((current_setting('b.take_removal')::jsonb#>>'{commands,0,commandId}')::uuid,
  (current_setting('b.take_removal')::jsonb#>>'{commands,0,leaseToken}')::uuid,
  jsonb_build_object('outcome','refused','reason','controller_busy'))->>'state','queued',
  'a refused removal requeues with backoff instead of becoming terminal');
update atum_private.browser_import_commands set next_attempt_at=clock_timestamp()-interval '1 second'
  where kind='removal' and subject_id=current_setting('b.removal')::uuid;
select set_config('b.take_removal2',pg_temp.take_commands()::text,true);
select is(pg_temp.complete_command((current_setting('b.take_removal2')::jsonb#>>'{commands,0,commandId}')::uuid,
  (current_setting('b.take_removal2')::jsonb#>>'{commands,0,leaseToken}')::uuid,
  jsonb_build_object('removalId',current_setting('b.removal'),'outcome','removed',
    'counts',jsonb_build_object('siteCount',0,'cookieCount',0,'originCount',0),
    'removedAt',current_setting('b.now_ms')::bigint,'removalTombstoneCommitted',true,'valuesRecorded',false))
  ->'receipt'->>'outcome','removed','the removal completes only after both computer and Mac evidence exist');

select is(pg_temp.admit(pg_temp.transfer('28300000-0000-4000-8000-000000000107',p_created=>
    floor(extract(epoch from clock_timestamp())*1000)::bigint,p_expires=>floor(extract(epoch from clock_timestamp())*1000)::bigint+600000))->>'outcome',
  'accepted','fresh consent created after the removal is admitted');
select is(atum.browser_import_recipient_publish(current_setting('b.controller')::uuid,repeat('d',64),
  current_setting('b.computer')::uuid,pg_temp.recipient_record(8,2),true)->>'attachmentEpoch','8',
  'a higher attachment epoch is published monotonically');
select ok((select state='refused' and payload is null from atum_private.browser_import_commands
  where kind='load' and subject_id='28300000-0000-4000-8000-000000000107'),
  'publishing a higher epoch purges every older load command');

select is(pg_temp.admit(pg_temp.transfer('28300000-0000-4000-8000-000000000108',p_epoch=>8))->>'outcome','accepted',
  'the current attachment epoch accepts a new load');
select set_config('b.lease_take1',pg_temp.take_commands()::text,true);
update atum_private.browser_import_commands set lease_expires_at=clock_timestamp()-interval '1 second'
  where command_id=(current_setting('b.lease_take1')::jsonb#>>'{commands,0,commandId}')::uuid;
select set_config('b.lease_take2',pg_temp.take_commands()::text,true);
select isnt(current_setting('b.lease_take1')::jsonb#>>'{commands,0,leaseToken}',
  current_setting('b.lease_take2')::jsonb#>>'{commands,0,leaseToken}',
  'a stale take receives a new lease token on its second delivery');
select throws_ok($q$select pg_temp.complete_command(
    (current_setting('b.lease_take2')::jsonb#>>'{commands,0,commandId}')::uuid,
    (current_setting('b.lease_take2')::jsonb#>>'{commands,0,leaseToken}')::uuid,
    jsonb_build_object('importId','28300000-0000-4000-8000-000000000108','binding',jsonb_build_object(
        'ownerUserId','@owner:browser-import.test','agentPrincipal',current_setting('b.agent'),'computerId',current_setting('b.computer')),
      'attachmentEpoch',8,'outcome','loaded','counts',jsonb_build_object('siteCount',4,'cookieCount',20001,'originCount',0),
      'loadedAt',current_setting('b.now_ms')::bigint,'valuesRecorded',false))$q$,
  'P0001','browser_import_invalid','controller counts above the cookie ceiling are refused before mutation');
select is(pg_temp.complete_command((current_setting('b.lease_take2')::jsonb#>>'{commands,0,commandId}')::uuid,
  (current_setting('b.lease_take2')::jsonb#>>'{commands,0,leaseToken}')::uuid,
  jsonb_build_object('importId','28300000-0000-4000-8000-000000000108','binding',jsonb_build_object(
      'ownerUserId','@owner:browser-import.test','agentPrincipal',current_setting('b.agent'),'computerId',current_setting('b.computer')),
    'attachmentEpoch',8,'outcome','loaded','counts',jsonb_build_object('siteCount',4,'cookieCount',5,'originCount',0),
    'loadedAt',current_setting('b.now_ms')::bigint,'valuesRecorded',false))->>'state','complete',
  'the current lease can complete the redelivered load');
select is(pg_temp.complete_command((current_setting('b.lease_take1')::jsonb#>>'{commands,0,commandId}')::uuid,
  (current_setting('b.lease_take1')::jsonb#>>'{commands,0,leaseToken}')::uuid,
  jsonb_build_object('outcome','refused','reason','stale_worker'))->>'state','complete',
  'a stale first delivery cannot turn an already succeeded admission into refused');

select is(pg_temp.admit(pg_temp.transfer('28300000-0000-4000-8000-000000000109',p_epoch=>8))->>'outcome','accepted',
  'a short-lived load enters the queue before its TTL sweep');
update atum_private.browser_import_commands set expires_at=clock_timestamp()-interval '1 second'
  where kind='load' and subject_id='28300000-0000-4000-8000-000000000109';
update atum_private.browser_import_admissions set expires_at=clock_timestamp()-interval '1 second'
  where import_id='28300000-0000-4000-8000-000000000109';
select is((atum_private.browser_import_sweep(clock_timestamp()))::text,'1','the TTL sweep purges one expired queued payload');
select ok((select state='refused' and payload is null from atum_private.browser_import_commands
  where subject_id='28300000-0000-4000-8000-000000000109'),'an expired queued load is terminally refused and purged');

select is(pg_temp.admit(pg_temp.transfer('28300000-0000-4000-8000-000000000110',p_epoch=>8))->>'outcome','accepted','pending load one is admitted');
select is(pg_temp.admit(pg_temp.transfer('28300000-0000-4000-8000-000000000111',p_epoch=>8))->>'outcome','accepted','pending load two is admitted');
select is(pg_temp.admit(pg_temp.transfer('28300000-0000-4000-8000-000000000112',p_epoch=>8))->>'outcome','accepted','pending load three is admitted');
select is(pg_temp.admit(pg_temp.transfer('28300000-0000-4000-8000-000000000113',p_epoch=>8))->>'reason','capacity_exceeded',
  'a fourth pending load for one computer is refused by the storage bound');

select set_config('b.removal2','28300000-0000-4000-8000-000000000202',true);
select is(atum.browser_session_removal_request(current_setting('b.owner')::uuid,current_setting('b.agent')::uuid,
  jsonb_build_object('removalId',current_setting('b.removal2'),'expectedAttachmentEpoch',8,
    'scope',jsonb_build_object('kind','sites','sitesDigest',repeat('S',43),'siteCount',1,
      'encryptedSites',jsonb_build_object('hpkeKeyId',atum_private.b64u(extensions.digest(decode(repeat('44',32),'hex'),'sha256')),
        'plaintextEncoding','RFC8785_JCS_UTF8','ciphertext',repeat('A',43),'ciphertextDigest',repeat('1',64)))))
  ->>'outcome','queued','a bounded selected-site removal purges the pending loads');
select set_config('b.take_removal3',pg_temp.take_commands()::text,true);
select is(pg_temp.complete_command((current_setting('b.take_removal3')::jsonb#>>'{commands,0,commandId}')::uuid,
  (current_setting('b.take_removal3')::jsonb#>>'{commands,0,leaseToken}')::uuid,
  jsonb_build_object('removalId',current_setting('b.removal2'),'outcome','removed',
    'counts',jsonb_build_object('siteCount',1,'cookieCount',2,'originCount',0),
    'removedAt',current_setting('b.now_ms')::bigint,'removalTombstoneCommitted',true,'valuesRecorded',false))
  ->'receipt'->>'outcome','pending_offline','computer completion alone leaves the active Mac pending');
select ok((select encrypted_sites is null from atum_private.browser_session_removals
  where removal_id=current_setting('b.removal2')::uuid),'computer completion purges the selected-site ciphertext');
update atum_private.device_services set state='revoked',revoked_at=clock_timestamp()
  where device_service_id=current_setting('b.device')::uuid;
select is((select state from atum_private.browser_session_removals where removal_id=current_setting('b.removal2')::uuid),'complete',
  'revoking an owner device releases its pending removal acknowledgement');
update atum_private.device_services set state='active',revoked_at=null
  where device_service_id=current_setting('b.device')::uuid;

select throws_ok($q$select atum.browser_session_removal_request(
    current_setting('b.owner')::uuid,current_setting('b.agent')::uuid,
    jsonb_build_object('removalId','28300000-0000-4000-8000-000000000299','expectedAttachmentEpoch',8,
      'scope',jsonb_build_object('kind','sites','sitesDigest',repeat('S',43),'siteCount',1,
        'encryptedSites',jsonb_build_object('hpkeKeyId',atum_private.b64u(extensions.digest(decode(repeat('44',32),'hex'),'sha256')),
          'plaintextEncoding','RFC8785_JCS_UTF8','ciphertext',repeat('A',1398103),'ciphertextDigest',repeat('1',64)))))$q$,
  'P0001','browser_import_invalid','selected-site removal ciphertext above 1 MiB is refused');

select set_config('b.removal3','28300000-0000-4000-8000-000000000203',true);
select is(atum.browser_session_removal_request(current_setting('b.owner')::uuid,current_setting('b.agent')::uuid,
  jsonb_build_object('removalId',current_setting('b.removal3'),'expectedAttachmentEpoch',8,
    'scope',jsonb_build_object('kind','all')))->>'outcome','queued','a deletion command is available for attempt-cap evidence');
update atum_private.browser_import_commands set attempt_count=5,next_attempt_at=clock_timestamp()-interval '1 second'
  where kind='removal' and subject_id=current_setting('b.removal3')::uuid;
select is(pg_temp.take_commands()#>>'{failures,0,receipt,reason}','attempt_limit',
  'a deletion command is surfaced as failed after its bounded attempts are exhausted');
delete from atum_private.browser_import_pending_acks where kind='removal' and subject_id=current_setting('b.removal3')::uuid;

select set_config('b.erase','28300000-0000-4000-8000-000000000301',true);
select is(atum.browser_import_erase_context(current_setting('b.owner')::uuid,current_setting('b.agent')::uuid,
  current_setting('b.device')::uuid,atum_private.key_id(pg_temp.unb64u(current_setting('k.approval'))))->>'signerState','active',
  'erase context requires the active owner approval key before mutation');
select is(atum.browser_erase_request(current_setting('b.owner')::uuid,current_setting('b.agent')::uuid,
  jsonb_build_object('erasureId',current_setting('b.erase'),'storageEraseRequestId','28300000-0000-4000-8000-000000000302',
    'expectedAttachmentEpoch',8,'eraseEpoch',3,'scope','agent_deletion',
    'signer',jsonb_build_object('deviceServiceId',current_setting('b.device'),
      'approvalKeyId',atum_private.key_id(pg_temp.unb64u(current_setting('k.approval')))),
    'signatureAlgorithm','ECDSA_P256_SHA256_P1363','signature',repeat('B',86)),true)->>'outcome','pending_offline',
  'an approval-key-verified erase commits its authoritative tombstone');
select is(pg_temp.admit(pg_temp.transfer('28300000-0000-4000-8000-000000000114',p_epoch=>8))->>'reason','erase_pending_offline',
  'an import is refused while erase is pending');
select is(atum.browser_import_ack_context(current_setting('b.owner')::uuid,current_setting('b.agent')::uuid,'erase',
  current_setting('b.erase')::uuid,current_setting('b.device')::uuid)->>'pending','true',
  'erase acknowledgement context exposes the pending Mac scope');
select is(pg_temp.ack('erase',current_setting('b.erase')::uuid,5,99)->>'reason','wrong_erase_epoch',
  'ack commit validates erase epoch before mutating the pending row or sequence floor');
select is((select next_sequence::text from atum_private.browser_import_ack_sequence_floors
  where device_service_id=current_setting('b.device')::uuid),'5','a wrong erase epoch does not advance the existing sequence floor');
select is(pg_temp.ack('erase',current_setting('b.erase')::uuid,5,3)->>'deviceStillPending','false',
  'the valid Mac erase acknowledgement clears only its pending scope');
select ok((select state='pending_offline' and receipt is null and computer_completed_at is null
  from atum_private.browser_erase_tombstones where erasure_id=current_setting('b.erase')::uuid),
  'a Mac acknowledgement alone cannot fabricate a complete erase receipt');

select set_config('b.take_erase',pg_temp.take_commands()::text,true);
select is(pg_temp.complete_command((current_setting('b.take_erase')::jsonb#>>'{commands,0,commandId}')::uuid,
  (current_setting('b.take_erase')::jsonb#>>'{commands,0,leaseToken}')::uuid,
  jsonb_build_object('outcome','refused','reason','controller_busy'))->>'state','queued',
  'a refused erase requeues with backoff instead of becoming terminal');
update atum_private.browser_import_commands set next_attempt_at=clock_timestamp()-interval '1 second'
  where kind='erase' and subject_id=current_setting('b.erase')::uuid;
select set_config('b.take_erase2',pg_temp.take_commands()::text,true);
select throws_ok(format($q$select pg_temp.complete_command(%L::uuid,%L::uuid,%L::jsonb)$q$,
    current_setting('b.take_erase2')::jsonb#>>'{commands,0,commandId}',
    current_setting('b.take_erase2')::jsonb#>>'{commands,0,leaseToken}',
    (jsonb_build_object('erasureId',current_setting('b.erase'),'outcome','complete','eraseEpoch',3,
      'completedAt',current_setting('b.now_ms')::bigint,'erasedScopes',jsonb_build_array(
        'browser_profiles','retained_bundles','snapshots','backups','pending_transfers'),
      'tombstoneCommitted',true,'valuesRecorded',false,'unexpected',1))::text),
  'P0001','browser_import_invalid','controller completion refuses result keys outside the allowlist');
select is(pg_temp.complete_command((current_setting('b.take_erase2')::jsonb#>>'{commands,0,commandId}')::uuid,
  (current_setting('b.take_erase2')::jsonb#>>'{commands,0,leaseToken}')::uuid,
  jsonb_build_object('erasureId',current_setting('b.erase'),'outcome','complete','eraseEpoch',3,
    'completedAt',current_setting('b.now_ms')::bigint,'erasedScopes',jsonb_build_array(
      'browser_profiles','retained_bundles','snapshots','backups','pending_transfers'),
    'tombstoneCommitted',true,'valuesRecorded',false))->'receipt'->>'outcome','complete',
  'computer completion plus all Mac acknowledgements completes all six erase scopes');
select is(pg_temp.ack('erase',current_setting('b.erase')::uuid,5,3)->>'reason','device_not_pending',
  'an acknowledgement cannot replay after the device left the pending set');

select ok(not has_table_privilege('service_role','atum_private.browser_import_admissions','SELECT')
  and has_function_privilege('service_role','atum.browser_import_transfer_admit(uuid,uuid,jsonb,jsonb,boolean)','EXECUTE')
  and not has_function_privilege('authenticated','atum.browser_import_transfer_admit(uuid,uuid,jsonb,jsonb,boolean)','EXECUTE'),
  'browser import rows are private and reachable only through service-role functions');

select * from finish();
rollback;
