begin;
create extension if not exists pgtap with schema extensions;
select plan(61);

select has_table('atum','agent_session_requests','owner requests are durable');
select has_table('atum','agent_action_grants','agent grants are durable');
select has_column('atum','agent_action_grants','consumed_receipt_id','future receipt pointer is allocated');
select ok((select is_nullable='YES' from information_schema.columns
  where table_schema='atum' and table_name='agent_action_grants' and column_name='consumed_receipt_id'),
  'the future receipt pointer remains nullable across the 0040 to 0041 handoff');
select ok(exists(select 1 from pg_constraint
  where conrelid='atum.agent_sessions'::regclass and conname='agent_sessions_current_request_fk'
    and not condeferrable),'the current request FK lands immediately and is not deferred');
select ok((select relrowsecurity from pg_class where oid='atum.agent_session_requests'::regclass),
  'request RLS is enabled');
select ok((select relrowsecurity from pg_class where oid='atum.agent_action_grants'::regclass),
  'grant RLS is enabled');
select ok(not has_table_privilege('service_role','atum.agent_action_grants','SELECT'),
  'the shell cannot enumerate grants directly');
select ok(not has_function_privilege('service_role','atum.build_agent_grant_request(uuid)','EXECUTE'),
  'grant request builder is private');
select ok(not has_function_privilege('service_role','atum.agent_grant_effect_is_valid(jsonb,boolean)','EXECUTE'),
  'effect validator is private');
select ok(has_function_privilege('service_role','atum.open_or_join_agent_session(uuid,uuid,uuid,text)','EXECUTE'),
  'owner ingress is available only through its definer function');
select ok(not has_function_privilege('service_role','atum.propose_agent_grant(uuid,uuid,bigint,bytea,text,text,text,jsonb,boolean,text,boolean,boolean,integer)','EXECUTE'),
  'the authority-free proposal helper is private after 0041');
select ok(has_function_privilege('service_role','atum.propose_agent_grant(bytea,uuid,text,uuid,bigint,uuid,bytea,text,text,text,jsonb,boolean,text,boolean,boolean,integer,uuid[])','EXECUTE'),
  'proposal ingress requires the complete bearer lease authority tuple');
select ok(not has_function_privilege('service_role','atum.get_next_agent_grant_for_signing(text)','EXECUTE'),
  'the shell cannot poll signing work');
select ok(has_function_privilege('atum_execution_request_authority','atum.get_next_agent_grant_for_signing(text)','EXECUTE'),
  'the isolated authority can poll signing work');
select ok(has_function_privilege('atum_execution_request_authority','atum.get_agent_grant_for_signing(uuid,text)','EXECUTE'),
  'the isolated authority can read one signing payload');
select ok(has_function_privilege('atum_execution_request_authority','atum.store_agent_grant_signature(uuid,text,text,text)','EXECUTE'),
  'the isolated authority can store one signature');

select set_config('test.p6_owner',gen_random_uuid()::text,true);
select set_config('test.p6_other',gen_random_uuid()::text,true);
select set_config('test.p6_pairing',gen_random_uuid()::text,true);
select set_config('test.p6_installation',gen_random_uuid()::text,true);
select set_config('test.p6_other_pairing',gen_random_uuid()::text,true);
select set_config('test.p6_other_installation',gen_random_uuid()::text,true);
select set_config('test.p6_conversation_a',gen_random_uuid()::text,true);
select set_config('test.p6_conversation_b',gen_random_uuid()::text,true);
select set_config('test.p6_message_a',gen_random_uuid()::text,true);
select set_config('test.p6_message_b',gen_random_uuid()::text,true);
insert into auth.users(id,email,created_at,updated_at) values
  (current_setting('test.p6_owner')::uuid,'p6-0040-owner@example.test',now(),now()),
  (current_setting('test.p6_other')::uuid,'p6-0040-other@example.test',now(),now());
insert into atum.device_pairings(id,user_id,display_name,code_digest,state,expires_at) values
  (current_setting('test.p6_pairing')::uuid,current_setting('test.p6_owner')::uuid,
    'P6 Owner Mac',decode(repeat('31',32),'hex'),'issued',now()+interval '5 minutes'),
  (current_setting('test.p6_other_pairing')::uuid,current_setting('test.p6_other')::uuid,
    'P6 Other Mac',decode(repeat('32',32),'hex'),'issued',now()+interval '5 minutes');
insert into atum.device_installations(
  id,user_id,pairing_id,installation_nonce_digest,display_name,client_version
) values
  (current_setting('test.p6_installation')::uuid,current_setting('test.p6_owner')::uuid,
    current_setting('test.p6_pairing')::uuid,decode(repeat('33',32),'hex'),'P6 Owner Mac','0.7.7'),
  (current_setting('test.p6_other_installation')::uuid,current_setting('test.p6_other')::uuid,
    current_setting('test.p6_other_pairing')::uuid,decode(repeat('34',32),'hex'),'P6 Other Mac','0.7.7');
insert into atum.device_credentials(installation_id,credential_digest,expires_at) values
  (current_setting('test.p6_installation')::uuid,decode(repeat('35',32),'hex'),now()+interval '7 days'),
  (current_setting('test.p6_other_installation')::uuid,decode(repeat('36',32),'hex'),now()+interval '7 days');
insert into atum.conversations(id,user_id) values
  (current_setting('test.p6_conversation_a')::uuid,current_setting('test.p6_owner')::uuid),
  (current_setting('test.p6_conversation_b')::uuid,current_setting('test.p6_owner')::uuid);
insert into atum.conversation_participants(conversation_id,participant_type,user_id,display_name) values
  (current_setting('test.p6_conversation_a')::uuid,'user',current_setting('test.p6_owner')::uuid,'P6 Owner'),
  (current_setting('test.p6_conversation_b')::uuid,'user',current_setting('test.p6_owner')::uuid,'P6 Owner');
insert into atum.messages(id,conversation_id,sender_type,sender_id,content) values
  (current_setting('test.p6_message_a')::uuid,current_setting('test.p6_conversation_a')::uuid,
    'user',current_setting('test.p6_owner'),'dọn dẹp ổ đĩa giúp mình'),
  (current_setting('test.p6_message_b')::uuid,current_setting('test.p6_conversation_b')::uuid,
    'user',current_setting('test.p6_owner'),'và dọn thư mục này');

select set_config('test.p6_open_a',atum.open_or_join_agent_session(
  current_setting('test.p6_owner')::uuid,current_setting('test.p6_installation')::uuid,
  current_setting('test.p6_message_a')::uuid,'vi-VN')::text,true);
select is(current_setting('test.p6_open_a')::jsonb->>'status','ok','the owner opens a session');
select is(current_setting('test.p6_open_a')::jsonb->>'joined','false','the first request opens rather than joins');
select set_config('test.p6_session',current_setting('test.p6_open_a')::jsonb->>'session_id',true);
select set_config('test.p6_request_a',current_setting('test.p6_open_a')::jsonb->>'request_id',true);
select is((select count(*)::integer from atum.agent_session_leases
  where session_id=current_setting('test.p6_session')::uuid),0,
  'owner open creates no device lease');
select is((atum.open_or_join_agent_session(
  current_setting('test.p6_owner')::uuid,current_setting('test.p6_installation')::uuid,
  current_setting('test.p6_message_a')::uuid,'vi-VN')->>'request_id'),
  current_setting('test.p6_request_a'),'an exact owner replay reuses the durable request');
select set_config('test.p6_open_b',atum.open_or_join_agent_session(
  current_setting('test.p6_owner')::uuid,current_setting('test.p6_installation')::uuid,
  current_setting('test.p6_message_b')::uuid,'vi-VN')::text,true);
select is(current_setting('test.p6_open_b')::jsonb->>'session_id',current_setting('test.p6_session'),
  'a second conversation joins the same installation session');
select is((current_setting('test.p6_open_b')::jsonb->>'request_sequence')::integer,2,
  'joined requests receive a monotonic sequence');
select set_config('test.p6_request_b',current_setting('test.p6_open_b')::jsonb->>'request_id',true);
select is((select conversation_id from atum.agent_session_requests
  where id=current_setting('test.p6_request_b')::uuid),current_setting('test.p6_conversation_b')::uuid,
  'the request retains its own conversation provenance');
select is(atum.open_or_join_agent_session(
  current_setting('test.p6_owner')::uuid,current_setting('test.p6_other_installation')::uuid,
  current_setting('test.p6_message_a')::uuid,'vi-VN'),null,
  'an installation owned by another account is indistinguishable from missing');
select throws_ok(format('update atum.agent_session_requests set sequence=9 where id=%L::uuid',
  current_setting('test.p6_request_a')),'22023',null,'request identity is immutable');

insert into atum.agent_session_leases(
  session_id,device_installation_id,lease_fence,boot_id,client_version,
  claim_key_digest,lease_expires_at
) values(
  current_setting('test.p6_session')::uuid,current_setting('test.p6_installation')::uuid,1,
  'boot-0040','0.7.7',decode(repeat('41',32),'hex'),now()+interval '90 seconds'
);

select throws_ok(format(
  'select atum.propose_agent_grant(%L::uuid,%L::uuid,1,decode(repeat(''42'',32),''hex''),''Empty effect'',''true'',''shell'',''{"items":[],"paths":[]}'',true,null,true,true,600)',
  current_setting('test.p6_session'),current_setting('test.p6_request_b')),
  '22023',null,'a measured effect cannot be structurally empty');
select throws_ok(format(
  'select atum.propose_agent_grant(%L::uuid,%L::uuid,1,decode(repeat(''42'',32),''hex''),''Wrong request'',''true'',''shell'',''{}'',false,null,true,true,600)',
  current_setting('test.p6_session'),gen_random_uuid()),
  '22023','request_not_in_session','an explicit foreign or missing request id is refused rather than substituted');
select set_config('test.p6_proposal',atum.propose_agent_grant(
  current_setting('test.p6_session')::uuid,current_setting('test.p6_request_b')::uuid,1,
  decode(repeat('43',32),'hex'),'Xoá bộ nhớ đệm','printf ''xin chào''','shell',
  '{"items":[{"label":"Files","value":"431"}],"paths":["/tmp/cache"]}'::jsonb,
  true,null,false,true,600)::text,true);
select is(current_setting('test.p6_proposal')::jsonb->>'status','ok','a live session proposes a grant');
select is(current_setting('test.p6_proposal')::jsonb->>'replayed','false','the first proposal is new');
select set_config('test.p6_grant',current_setting('test.p6_proposal')::jsonb->>'grant_id',true);
select is((select state from atum.agent_sessions where id=current_setting('test.p6_session')::uuid),
  'waiting_approval','proposal moves the session to waiting approval');
select is(atum.propose_agent_grant(
  current_setting('test.p6_session')::uuid,current_setting('test.p6_request_b')::uuid,1,
  decode(repeat('43',32),'hex'),'Xoá bộ nhớ đệm','printf ''xin chào''','shell',
  '{"items":[{"label":"Files","value":"431"}],"paths":["/tmp/cache"]}'::jsonb,
  true,null,false,true,600)->>'replayed','true','an exact proposal replay is idempotent');
select throws_ok(format(
  'select atum.propose_agent_grant(%L::uuid,%L::uuid,1,decode(repeat(''43'',32),''hex''),''Changed'',''printf changed'',''shell'',''{"items":[],"paths":[]}'',false,null,false,true,600)',
  current_setting('test.p6_session'),current_setting('test.p6_request_b')),
  '23505',null,'a conflicting proposal replay is loud');
select is(atum.approve_agent_grant(
  current_setting('test.p6_other')::uuid,current_setting('test.p6_grant')::uuid,'approve'),null,
  'a wrong owner cannot confirm that a grant exists');
select is(atum.approve_agent_grant(
  current_setting('test.p6_owner')::uuid,current_setting('test.p6_grant')::uuid,'approve')->>'state',
  'approved','the owner approves a live grant');
select ok((select grant_request is not null and grant_request_key_id is null
  and grant_request_canonical is null and grant_request_signature is null
  from atum.agent_action_grants where id=current_setting('test.p6_grant')::uuid),
  'approval creates the legal built-but-unsigned phase');
select is((select grant_request#>>'{subject,installation_id}' from atum.agent_action_grants
  where id=current_setting('test.p6_grant')::uuid),current_setting('test.p6_installation'),
  'the signed request is pinned to the server-derived installation');
select ok((select not (grant_request ? 'claimed_domain') from atum.agent_action_grants
  where id=current_setting('test.p6_grant')::uuid),
  'an absent claimed domain is omitted rather than signed as null');
select is((select state from atum.agent_sessions where id=current_setting('test.p6_session')::uuid),
  'running','the decided grant returns the session to running');

insert into atum.execution_request_signing_keys(key_id,public_key,state)
values('p6-test-key',decode(repeat('51',32),'hex'),'active');
select is(atum.get_next_agent_grant_for_signing('p6-test-key'),current_setting('test.p6_grant')::uuid,
  'the authority poll discovers the built unsigned grant');
select set_config('test.p6_canonical',atum.get_agent_grant_for_signing(
  current_setting('test.p6_grant')::uuid,'p6-test-key')->>'canonical_grant_request',true);
select is(current_setting('test.p6_canonical'),(select atum.action_canonical_json(grant_request)
  from atum.agent_action_grants where id=current_setting('test.p6_grant')::uuid),
  'the authority receives the frozen canonical JSON bytes');
select throws_ok(format(
  'select atum.store_agent_grant_signature(%L::uuid,''p6-test-key'',''{}'',repeat(''A'',86))',
  current_setting('test.p6_grant')),'22023',null,'the signer cannot bind different canonical bytes');
select ok(atum.store_agent_grant_signature(current_setting('test.p6_grant')::uuid,'p6-test-key',
  current_setting('test.p6_canonical'),repeat('A',86)),'the authority stores a valid detached signature');
select ok((select grant_request_key_id='p6-test-key' and grant_request_signature=repeat('A',86)
  and grant_request_canonical=current_setting('test.p6_canonical')
  from atum.agent_action_grants where id=current_setting('test.p6_grant')::uuid),
  'the signature triple lands together');
select ok(atum.store_agent_grant_signature(current_setting('test.p6_grant')::uuid,'p6-test-key',
  current_setting('test.p6_canonical'),repeat('A',86)),'an identical signature replay is idempotent');
select set_config('test.p6_other_signature',rtrim(translate(replace(
  encode(decode(repeat('52',64),'hex'),'base64'),E'\n',''),'+/','-_'),'='),true);
select throws_ok(format(
  'select atum.store_agent_grant_signature(%L::uuid,''p6-test-key'',%L,%L)',
  current_setting('test.p6_grant'),current_setting('test.p6_canonical'),current_setting('test.p6_other_signature')),
  '23505',null,'a different signature conflicts');
select throws_ok(format('update atum.agent_action_grants set grant_request_signature=null where id=%L::uuid',
  current_setting('test.p6_grant')),'22023',null,'the signature transition cannot be reversed');
select is(atum.get_next_agent_grant_for_signing('p6-test-key'),null,
  'signed grants leave the authority queue');

select set_config('test.p6_decline',atum.propose_agent_grant(
  current_setting('test.p6_session')::uuid,current_setting('test.p6_request_a')::uuid,1,
  decode(repeat('44',32),'hex'),'Không làm','printf no','shell','{}'::jsonb,false,null,true,true,30)
  ->>'grant_id',true);
select is(atum.approve_agent_grant(current_setting('test.p6_owner')::uuid,
  current_setting('test.p6_decline')::uuid,'decline')->>'state','declined',
  'the owner can decline without building signing bytes');
select ok((select grant_request is null and approved_at is null from atum.agent_action_grants
  where id=current_setting('test.p6_decline')::uuid),'decline mints no authority payload');
select set_config('test.p6_boundary',atum.propose_agent_grant(
  current_setting('test.p6_session')::uuid,current_setting('test.p6_request_a')::uuid,1,
  decode(repeat('45',32),'hex'),'Bounded command',repeat('x',65536),'shell','{}'::jsonb,
  false,null,true,true,30)::text,true);
select is(current_setting('test.p6_boundary')::jsonb->>'status','ok',
  'the frozen 65536-byte command boundary is accepted');
select throws_ok(format(
  'select atum.propose_agent_grant(%L::uuid,%L::uuid,1,decode(repeat(''46'',32),''hex''),''Too large'',repeat(''x'',65537),''shell'',''{}'',false,null,true,true,30)',
  current_setting('test.p6_session'),current_setting('test.p6_request_a')),
  '22023','invalid_payload','65537 command bytes are refused with the named payload error');
select is(atum.approve_agent_grant(current_setting('test.p6_owner')::uuid,
  (current_setting('test.p6_boundary')::jsonb->>'grant_id')::uuid,'decline')->>'state','declined',
  'the boundary fixture can be closed without minting authority');
select lives_ok(format('update atum.agent_action_grants set state=''expired'' where id=%L::uuid',
  current_setting('test.p6_grant')),'an approved signed grant can later expire');
select ok((select approved_at is not null and grant_request is not null
  from atum.agent_action_grants where id=current_setting('test.p6_grant')::uuid),
  'expiry retains the immutable approval and signed request evidence');
select throws_ok(format('update atum.agent_action_grants set command=%L where id=%L::uuid',
  'tampered',current_setting('test.p6_grant')),'22023',null,'approved command bytes are immutable');
select throws_ok(format(
  'insert into atum.agent_action_grants(session_id,request_id,user_id,device_installation_id,session_lease_fence,proposal_key_digest,label,command,command_medium,effect,effect_measured,reversible,cancellable,request_fingerprint,expires_at,grant_request_signature) values(%L::uuid,%L::uuid,%L::uuid,%L::uuid,1,decode(repeat(''61'',32),''hex''),''x'',''x'',''shell'',''{}'',false,true,true,repeat(''a'',64),now()+interval ''1 minute'',repeat(''A'',86))',
  current_setting('test.p6_session'),current_setting('test.p6_request_a'),current_setting('test.p6_owner'),
  current_setting('test.p6_installation')),
  '23514',null,'a signature cannot exist without its request and complete triple');
select ok(exists(select 1 from pg_indexes where schemaname='atum'
  and indexname='agent_action_grants_signing_idx'),'the unsigned approval queue has a partial index');
select ok(exists(select 1 from pg_constraint where conrelid='atum.agent_action_grants'::regclass
  and conname='agent_action_grants_request_fk'),'grants are composite-bound to their session request');
select ok(not exists(select 1 from pg_constraint where conrelid='atum.agent_action_grants'::regclass
  and pg_get_constraintdef(oid)~'''(shell|machine|applescript|http|url|tool-call)'''),
  'command medium and claimed domain have no catalog enum in DDL');
select is((select count(*)::integer from atum.agent_session_events
  where session_id=current_setting('test.p6_session')::uuid and event_type='signed'),1,
  'the one-time signing transition is audited exactly once');

select * from finish();
rollback;
