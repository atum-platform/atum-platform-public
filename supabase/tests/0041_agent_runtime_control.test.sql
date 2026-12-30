begin;
create extension if not exists pgtap with schema extensions;
select plan(139);

select has_table('atum','agent_receipts','agent receipts exist');
select has_column('atum','action_executions','agent_session_id','child executions can carry session lineage');
select ok(exists(select 1 from pg_constraint where conrelid='atum.action_executions'::regclass
  and conname='action_executions_agent_session_owner_fk' and contype='f'),
  'execution lineage is composite-bound to the session owner');
select ok(exists(select 1 from pg_trigger where tgrelid='atum.action_executions'::regclass
  and tgname='action_executions_agent_session_stamp' and not tgisinternal),
  'the product execution insert path carries the session stamp');
select ok(exists(select 1 from pg_trigger where tgrelid='atum.action_executions'::regclass
  and tgname='action_executions_agent_session_binding_guard' and not tgisinternal),
  'execution session parentage is immutable after insert');
select ok(exists(select 1 from pg_trigger where tgrelid='atum.action_execution_attempts'::regclass
  and tgname='action_execution_attempts_agent_session_guard' and not tgisinternal),
  'attempt insertion independently refuses a dead session child');
select ok(not has_function_privilege('service_role','atum.stamp_agent_session_execution()','EXECUTE')
  and not has_function_privilege('service_role','atum.revoke_agent_session_children(uuid,text,timestamp with time zone)','EXECUTE'),
  'stamp and child-revocation mutations remain private helpers');
select ok((select relrowsecurity from pg_class where oid='atum.agent_receipts'::regclass),'receipt RLS is enabled');
select ok(not has_table_privilege('service_role','atum.agent_receipts','SELECT'),'runtime cannot enumerate receipts directly');
select ok(not has_function_privilege('service_role','atum.deliver_agent_session_requests(uuid,bigint)','EXECUTE'),
  'delivery mutation helper is private');
select ok(has_function_privilege('service_role','atum.claim_agent_session(bytea,text,text,bytea,uuid[])','EXECUTE'),
  'runtime can claim through one definer function');
select ok(has_function_privilege('service_role','atum.heartbeat_agent_session(bytea,uuid,text,uuid,bigint,timestamptz,integer[],integer[],uuid[])','EXECUTE'),
  'runtime can heartbeat through one definer function');
select ok(has_function_privilege('service_role','atum.get_agent_grant_delivery(bytea,uuid,text,uuid,bigint,uuid[])','EXECUTE')
  and not has_function_privilege('anon','atum.get_agent_grant_delivery(bytea,uuid,text,uuid,bigint,uuid[])','EXECUTE'),
  'only the service runtime can fetch exact signed grant delivery bytes');
select ok(not has_function_privilege('service_role','atum.resolve_agent_session_lease_path(bytea,text,uuid,bigint,uuid[],boolean)','EXECUTE'),
  'the lease-to-path resolver remains a private route-authentication helper');
select ok(has_function_privilege('service_role','atum.record_agent_receipts(bytea,uuid,text,uuid,bigint,jsonb,uuid[])','EXECUTE'),
  'runtime can report through one definer function');
select ok(has_function_privilege('service_role','atum.settle_agent_session(bytea,uuid,text,uuid,bigint,text,text,jsonb,uuid[])','EXECUTE'),
  'runtime can settle through one definer function');
select ok(has_function_privilege('service_role','atum.stop_agent_session(uuid,uuid)','EXECUTE'),
  'the owner route can stop through one definer function');
select ok(has_function_privilege('service_role','atum.get_agent_session_view(uuid,uuid)','EXECUTE'),
  'the owner route can read one session through a scoped definer function');
select ok(has_function_privilege('service_role','atum.list_agent_sessions(uuid,integer)','EXECUTE'),
  'the owner route can list sessions through a scoped definer function');
select ok(not has_function_privilege('service_role','atum.consume_agent_grant(bytea,uuid,text,uuid,bigint,uuid,uuid,uuid[])','EXECUTE'),
  'grant consumption remains private to the atomic report path');
select ok(exists(select 1 from pg_constraint where conrelid='atum.agent_action_grants'::regclass
  and conname='agent_action_grants_consumed_receipt_fk' and not condeferrable),
  'the consumed receipt FK arrives in 0041 and is immediate');
select ok(exists(select 1 from pg_indexes where schemaname='atum' and indexname='agent_receipts_grant_once_idx'),
  'a grant can be consumed by at most one receipt');
select ok(atum.agent_receipt_effect_is_valid('{"bytes":42,"nested":{"ok":true}}'::jsonb),
  'bounded safe-integer receipt facts are valid');
select ok(not atum.agent_receipt_effect_is_valid('{"unsafe":9007199254740992}'::jsonb),
  'unsafe integers are rejected before crossing languages');
select ok(not atum.agent_receipt_effect_is_valid('{"fraction":1.5}'::jsonb),
  'fractional receipt numbers are rejected');

select set_config('test.p6_owner',gen_random_uuid()::text,true);
select set_config('test.p6_other',gen_random_uuid()::text,true);
select set_config('test.p6_pairing',gen_random_uuid()::text,true);
select set_config('test.p6_installation',gen_random_uuid()::text,true);
select set_config('test.p6_other_pairing',gen_random_uuid()::text,true);
select set_config('test.p6_other_installation',gen_random_uuid()::text,true);
select set_config('test.p6_conversation',gen_random_uuid()::text,true);
select set_config('test.p6_message_a',gen_random_uuid()::text,true);
insert into auth.users(id,email,created_at,updated_at) values
  (current_setting('test.p6_owner')::uuid,'p6-0041-owner@example.test',now(),now()),
  (current_setting('test.p6_other')::uuid,'p6-0041-other@example.test',now(),now());
-- Enroll these synthetic Atum users before specialist admission (no app link is created).
update auth.users set email_confirmed_at = now() where id in (current_setting('test.p6_owner')::uuid, current_setting('test.p6_other')::uuid);
select atum.ensure_account_membership(id, extensions.digest(id::text, 'sha256'), null, 1)
from auth.users where id in (current_setting('test.p6_owner')::uuid, current_setting('test.p6_other')::uuid);
insert into atum.device_pairings(id,user_id,display_name,code_digest,state,expires_at) values
  (current_setting('test.p6_pairing')::uuid,current_setting('test.p6_owner')::uuid,
    'P6 Runtime Mac',decode(repeat('71',32),'hex'),'issued',now()+interval '5 minutes'),
  (current_setting('test.p6_other_pairing')::uuid,current_setting('test.p6_other')::uuid,
    'P6 Idle Mac',decode(repeat('72',32),'hex'),'issued',now()+interval '5 minutes');
insert into atum.device_installations(
  id,user_id,pairing_id,installation_nonce_digest,display_name,client_version
) values
  (current_setting('test.p6_installation')::uuid,current_setting('test.p6_owner')::uuid,
    current_setting('test.p6_pairing')::uuid,decode(repeat('73',32),'hex'),'P6 Runtime Mac','0.7.7'),
  (current_setting('test.p6_other_installation')::uuid,current_setting('test.p6_other')::uuid,
    current_setting('test.p6_other_pairing')::uuid,decode(repeat('74',32),'hex'),'P6 Idle Mac','0.7.7');
insert into atum.device_credentials(installation_id,credential_digest,expires_at) values
  (current_setting('test.p6_installation')::uuid,decode(repeat('75',32),'hex'),now()+interval '7 days'),
  (current_setting('test.p6_other_installation')::uuid,decode(repeat('76',32),'hex'),now()+interval '7 days');
insert into atum.conversations(id,user_id)
values(current_setting('test.p6_conversation')::uuid,current_setting('test.p6_owner')::uuid);
insert into atum.conversation_participants(conversation_id,participant_type,user_id,display_name)
values(current_setting('test.p6_conversation')::uuid,'user',current_setting('test.p6_owner')::uuid,'P6 Owner');
insert into atum.messages(id,conversation_id,sender_type,sender_id,content) values(
  current_setting('test.p6_message_a')::uuid,current_setting('test.p6_conversation')::uuid,
  'user',current_setting('test.p6_owner'),'dọn dẹp ổ đĩa giúp mình'
);
select set_config('test.p6_open',atum.open_or_join_agent_session(
  current_setting('test.p6_owner')::uuid,current_setting('test.p6_installation')::uuid,
  current_setting('test.p6_message_a')::uuid,'vi-VN')::text,true);
select set_config('test.p6_session',current_setting('test.p6_open')::jsonb->>'session_id',true);
select set_config('test.p6_request_a',current_setting('test.p6_open')::jsonb->>'request_id',true);

select set_config('test.p6_none',atum.claim_agent_session(
  decode(repeat('76',32),'hex'),'idle-boot','0.7.7',decode(repeat('77',32),'hex'),
  array[current_setting('test.p6_other')::uuid])::text,true);
select is(current_setting('test.p6_none')::jsonb->>'result','none','a paired device with no open session receives none');
select is(current_setting('test.p6_none')::jsonb->>'next_poll_seconds','5','claim backpressure is server directed');

select set_config('test.p6_claim',atum.claim_agent_session(
  decode(repeat('75',32),'hex'),'runtime-boot','0.7.7',decode(repeat('78',32),'hex'),
  array[current_setting('test.p6_owner')::uuid])::text,true);
select is(current_setting('test.p6_claim')::jsonb->>'result','claimed','the intended device claims the owner-opened session');
select is(current_setting('test.p6_claim')::jsonb#>>'{session,session_id}',current_setting('test.p6_session'),
  'claim returns the credential-derived session');
select is((current_setting('test.p6_claim')::jsonb#>>'{session,session_lease_fence}')::bigint,1::bigint,
  'the first claim uses fence one');
select ok(octet_length(current_setting('test.p6_claim')::jsonb#>>'{session,session_lease_token}') between 16 and 512
  and (current_setting('test.p6_claim')::jsonb#>>'{session,session_lease_token}')!~'[^!-~]',
  'the server-minted lease token satisfies the frozen visible-ASCII contract');
select is(current_setting('test.p6_claim')::jsonb#>>'{requests,0,text}','dọn dẹp ổ đĩa giúp mình',
  'claim delivers exact owner-authored request bytes');
select is((current_setting('test.p6_claim')::jsonb#>>'{requests,0,delivery_count}')::integer,1,
  'first delivery is visibly counted');
select set_config('test.p6_token',current_setting('test.p6_claim')::jsonb#>>'{session,session_lease_token}',true);
select is((select count(*)::integer from atum.agent_session_leases
  where session_id=current_setting('test.p6_session')::uuid and state='active'),1,'claim creates one active lease');

select set_config('test.p6_reclaim',atum.claim_agent_session(
  decode(repeat('75',32),'hex'),'runtime-boot','0.7.7',decode(repeat('78',32),'hex'),
  array[current_setting('test.p6_owner')::uuid])::text,true);
select is(current_setting('test.p6_reclaim')::jsonb->>'replayed','true','the same boot and claim key replay the lease');
select is(current_setting('test.p6_reclaim')::jsonb#>>'{session,session_lease_token}',current_setting('test.p6_token'),
  'an exact claim replay never derives or rotates the secret');
select is((current_setting('test.p6_reclaim')::jsonb#>>'{requests,0,delivery_count}')::integer,2,
  'a lost claim response produces visible at-least-once redelivery');

select set_config('test.p6_heartbeat',atum.heartbeat_agent_session(
  decode(repeat('75',32),'hex'),current_setting('test.p6_session')::uuid,
  'runtime-boot',current_setting('test.p6_token')::uuid,1,now(),
  array[1],array[]::integer[],array[current_setting('test.p6_owner')::uuid])::text,true);
select is(current_setting('test.p6_heartbeat')::jsonb->>'status','ok','the active lease heartbeats');
select is(jsonb_array_length(current_setting('test.p6_heartbeat')::jsonb->'requests'),0,
  'acknowledgement suppresses delivery at the same fence');
select is((select acknowledged_lease_fence from atum.agent_session_requests
  where id=current_setting('test.p6_request_a')::uuid),1::bigint,'acknowledgement is bound to the active fence');

select set_config('test.p6_message_b',gen_random_uuid()::text,true);
insert into atum.messages(id,conversation_id,sender_type,sender_id,content) values(
  current_setting('test.p6_message_b')::uuid,current_setting('test.p6_conversation')::uuid,
  'user',current_setting('test.p6_owner'),'và dọn thư mục này'
);
select set_config('test.p6_open_b',atum.open_or_join_agent_session(
  current_setting('test.p6_owner')::uuid,current_setting('test.p6_installation')::uuid,
  current_setting('test.p6_message_b')::uuid,'vi-VN')::text,true);
select set_config('test.p6_request_b',current_setting('test.p6_open_b')::jsonb->>'request_id',true);
select set_config('test.p6_heartbeat_b',atum.heartbeat_agent_session(
  decode(repeat('75',32),'hex'),current_setting('test.p6_session')::uuid,
  'runtime-boot',current_setting('test.p6_token')::uuid,1,now(),
  array[]::integer[],array[]::integer[],array[current_setting('test.p6_owner')::uuid])::text,true);
select is(current_setting('test.p6_heartbeat_b')::jsonb#>>'{requests,0,request_id}',current_setting('test.p6_request_b'),
  'heartbeat delivers a request appended after claim');
select set_config('test.p6_complete',atum.heartbeat_agent_session(
  decode(repeat('75',32),'hex'),current_setting('test.p6_session')::uuid,
  'runtime-boot',current_setting('test.p6_token')::uuid,1,now(),
  array[]::integer[],array[2],array[current_setting('test.p6_owner')::uuid])::text,true);
select is((select close_reason from atum.agent_session_requests where id=current_setting('test.p6_request_b')::uuid),
  'agent_completed','completion permanently closes the named request');
select is(jsonb_array_length(current_setting('test.p6_complete')::jsonb->'requests'),0,
  'closed requests are never redelivered');
select is((current_setting('test.p6_complete')::jsonb->>'closed_through_request_sequence')::integer,0,
  'closed-through is the contiguous prefix, not the highest closed request');

select set_config('test.p6_fenced',atum.claim_agent_session(
  decode(repeat('75',32),'hex'),'runtime-boot-2','0.7.7',decode(repeat('79',32),'hex'),
  array[current_setting('test.p6_owner')::uuid])::text,true);
select is((current_setting('test.p6_fenced')::jsonb#>>'{session,session_lease_fence}')::bigint,2::bigint,
  'a new process bumps the session fence');
select is((select state from atum.agent_session_leases where lease_token=current_setting('test.p6_token')::uuid),
  'superseded','fence bump retains and closes the historical lease');
select is(current_setting('test.p6_fenced')::jsonb#>>'{requests,0,request_id}',current_setting('test.p6_request_a'),
  'an acknowledgement at the old fence does not suppress delivery to the new process');
select throws_ok(format(
  'select atum.heartbeat_agent_session(decode(repeat(''75'',32),''hex''),%L::uuid,''runtime-boot'',%L::uuid,1,now(),array[]::integer[],array[]::integer[],array[%L::uuid])',
  current_setting('test.p6_session'),current_setting('test.p6_token'),current_setting('test.p6_owner')),
  '40001',null,'the superseded lease cannot heartbeat');
select is((select count(*)::integer from atum.agent_session_events
  where session_id=current_setting('test.p6_session')::uuid and event_type='fenced'),1,
  'the fence transition is audited');
select set_config('test.p6_token_2',current_setting('test.p6_fenced')::jsonb#>>'{session,session_lease_token}',true);
select throws_ok(format(
  'select atum.heartbeat_agent_session(decode(repeat(''75'',32),''hex''),%L::uuid,''runtime-boot-2'',%L::uuid,2,now(),array[]::integer[],array[]::integer[],array[%L::uuid])',
  gen_random_uuid(),current_setting('test.p6_token_2'),current_setting('test.p6_owner')),
  '40001',null,'heartbeat rejects a mismatched path locator before delivery mutation');

select set_config('test.p6_batch',jsonb_build_array(
  jsonb_build_object(
    'receipt_key','receipt-one','receipt_key_digest',repeat('80',32),'sequence',1,
    'request_id',current_setting('test.p6_request_a'),'operation','scan disk','outcome','succeeded',
    'detail','first','effect',jsonb_build_object('files',2),'resource_refs','[]'::jsonb,
    'started_at',now(),'completed_at',now()+interval '30 minutes'
  ),
  jsonb_build_object(
    'receipt_key','receipt-two','receipt_key_digest',repeat('81',32),'sequence',2,
    'request_id',current_setting('test.p6_request_b'),'operation','clean cache','outcome','partial',
    'effect',jsonb_build_object('bytes',42),'resource_refs','[]'::jsonb,
    'started_at',now(),'completed_at',now()+interval '30 minutes'
  ))::text,true);
select throws_ok(format(
  'select atum.record_agent_receipts(decode(repeat(''75'',32),''hex''),%L::uuid,''runtime-boot-2'',%L::uuid,2,%L::jsonb,array[%L::uuid])',
  gen_random_uuid(),current_setting('test.p6_token_2'),current_setting('test.p6_batch'),
  current_setting('test.p6_owner')),
  '22023','invalid_payload','report rejects a mismatched path without touching the named session');
select set_config('test.p6_report',atum.record_agent_receipts(
  decode(repeat('75',32),'hex'),current_setting('test.p6_session')::uuid,'runtime-boot-2',
  current_setting('test.p6_token_2')::uuid,2,current_setting('test.p6_batch')::jsonb,
  array[current_setting('test.p6_owner')::uuid])::text,true);
select is(current_setting('test.p6_report')::jsonb->>'status','ok','a two-receipt batch is accepted atomically');
select is((current_setting('test.p6_report')::jsonb->>'accepted_through_sequence')::integer,2,
  'the report ack carries the durable high-water mark');
select is((select count(*)::integer from atum.agent_receipts
  where session_id=current_setting('test.p6_session')::uuid),2,'both contiguous receipts are durable');
select ok((select bool_and(user_id=current_setting('test.p6_owner')::uuid
  and device_installation_id=current_setting('test.p6_installation')::uuid and session_lease_fence=2)
  from atum.agent_receipts where session_id=current_setting('test.p6_session')::uuid),
  'receipt authority fields are derived from the credential-bound session');
select is((select sum(count)::integer from atum.rate_limits where bucket='agent-receipt:'||current_setting('test.p6_session')),2,
  'the shared rate bucket is weighted by receipt count');

-- Keep the first batch in the previous window so the later live charge always
-- crosses a bucket boundary, even when the suite finishes in milliseconds.
update atum.rate_limits set window_start=window_start-interval '5 minutes'
where bucket='agent-receipt:'||current_setting('test.p6_session');

select set_config('test.p6_replay_report',atum.record_agent_receipts(
  decode(repeat('75',32),'hex'),current_setting('test.p6_session')::uuid,'runtime-boot-2',
  current_setting('test.p6_token_2')::uuid,2,current_setting('test.p6_batch')::jsonb,
  array[current_setting('test.p6_owner')::uuid])::text,true);
select is(current_setting('test.p6_replay_report')::jsonb->>'replayed','true',
  'a byte-identical pre-clamp replay is acknowledged');
select is((select count(*)::integer from atum.agent_receipts
  where session_id=current_setting('test.p6_session')::uuid),2,'exact replay writes no duplicate rows');
select is((select sum(count)::integer from atum.rate_limits where bucket='agent-receipt:'||current_setting('test.p6_session')),2,
  'exact replay consumes no receipt budget');
select throws_ok(format(
  'select atum.record_agent_receipts(decode(repeat(''75'',32),''hex''),%L::uuid,''runtime-boot-2'',%L::uuid,2,%L::jsonb,array[%L::uuid])',
  current_setting('test.p6_session'),current_setting('test.p6_token_2'),
  jsonb_set(current_setting('test.p6_batch')::jsonb,'{0,detail}','"changed"'::jsonb)::text,
  current_setting('test.p6_owner')),'23505',null,'a changed replay conflicts before any write');
select is((select count(*)::integer from atum.agent_receipts
  where session_id=current_setting('test.p6_session')::uuid),2,'conflicting replay leaves the batch unchanged');
select throws_ok(format(
  'select atum.record_agent_receipts(decode(repeat(''75'',32),''hex''),%L::uuid,''runtime-boot-2'',%L::uuid,2,%L::jsonb,array[%L::uuid])',
  current_setting('test.p6_session'),current_setting('test.p6_token_2'),
  jsonb_build_array(jsonb_build_object('receipt_key','gap','receipt_key_digest',repeat('82',32),
    'sequence',4,'request_id',current_setting('test.p6_request_a'),'operation','gap',
    'outcome','skipped','effect','{}'::jsonb,'resource_refs','[]'::jsonb,
    'started_at',now(),'completed_at',now()))::text,current_setting('test.p6_owner')),
  '40001',null,'a new batch must begin at the next durable sequence');
select throws_ok(format(
  'select atum.record_agent_receipts(decode(repeat(''75'',32),''hex''),%L::uuid,''runtime-boot-2'',%L::uuid,2,%L::jsonb,array[%L::uuid])',
  current_setting('test.p6_session'),current_setting('test.p6_token_2'),
  jsonb_build_array(jsonb_build_object('receipt_key','foreign','receipt_key_digest',repeat('82',32),
    'sequence',3,'request_id',gen_random_uuid(),'operation','foreign',
    'outcome','skipped','effect','{}'::jsonb,'resource_refs','[]'::jsonb,
    'started_at',now(),'completed_at',now()))::text,current_setting('test.p6_owner')),
  '22023',null,'a foreign request is rejected before the budget or receipt write');
select is((select sum(count)::integer from atum.rate_limits where bucket='agent-receipt:'||current_setting('test.p6_session')),2,
  'read-only request classification cannot charge the budget');

select throws_ok(format(
  'select atum.propose_agent_grant(decode(repeat(''75'',32),''hex''),%L::uuid,''runtime-boot-2'',%L::uuid,2,%L::uuid,decode(repeat(''82'',32),''hex''),''Wrong path'',''true'',''shell'',''{}'',false,null,true,true,60,array[%L::uuid])',
  gen_random_uuid(),current_setting('test.p6_token_2'),current_setting('test.p6_request_a'),
  current_setting('test.p6_owner')),
  '22023','invalid_payload','proposal rejects a mismatched path before minting authority');

select set_config('test.p6_unsigned_proposal',atum.propose_agent_grant(
  decode(repeat('75',32),'hex'),current_setting('test.p6_session')::uuid,'runtime-boot-2',
  current_setting('test.p6_token_2')::uuid,2,current_setting('test.p6_request_a')::uuid,
  decode(repeat('83',32),'hex'),'Delete cache','rm -rf cache','shell','{}',false,null,true,true,600,
  array[current_setting('test.p6_owner')::uuid])::text,true);
select set_config('test.p6_unsigned_grant',current_setting('test.p6_unsigned_proposal')::jsonb->>'grant_id',true);
select set_config('test.p6_unsigned_decision',atum.approve_agent_grant(
  current_setting('test.p6_owner')::uuid,current_setting('test.p6_unsigned_grant')::uuid,'approve')::text,true);
select is(current_setting('test.p6_unsigned_decision')::jsonb->>'state','approved',
  'the fixture grant reaches the legal approved-but-unsigned phase');
select ok(replay.value->>'state'='approved' and replay.value->>'replayed'='true',
  'an exact proposal replay reports the durable post-decision state')
from (select atum.propose_agent_grant(
  decode(repeat('75',32),'hex'),current_setting('test.p6_session')::uuid,'runtime-boot-2',
  current_setting('test.p6_token_2')::uuid,2,current_setting('test.p6_request_a')::uuid,
  decode(repeat('83',32),'hex'),'Delete cache','rm -rf cache','shell','{}',false,null,true,true,600,
  array[current_setting('test.p6_owner')::uuid]) as value) replay;
select throws_ok(format(
  'select atum.get_agent_grant_delivery(decode(repeat(''75'',32),''hex''),%L::uuid,''runtime-boot-2'',%L::uuid,2,array[%L::uuid])',
  current_setting('test.p6_unsigned_grant'),current_setting('test.p6_token_2'),
  current_setting('test.p6_owner')),
  '55000','grant_unsigned','approved-but-unsigned metadata cannot cross the executable delivery seam');
select set_config('test.p6_grant_batch',jsonb_build_array(jsonb_build_object(
  'receipt_key','receipt-three','receipt_key_digest',repeat('84',32),'sequence',3,
  'request_id',current_setting('test.p6_request_a'),'operation','delete cache','outcome','succeeded',
  'effect',jsonb_build_object('bytes',100),'resource_refs','[]'::jsonb,
  'grant_id',current_setting('test.p6_unsigned_grant'),'started_at',now(),'completed_at',now()
))::text,true);
select throws_ok(format(
  'select atum.record_agent_receipts(decode(repeat(''75'',32),''hex''),%L::uuid,''runtime-boot-2'',%L::uuid,2,%L::jsonb,array[%L::uuid])',
  current_setting('test.p6_session'),current_setting('test.p6_token_2'),
  current_setting('test.p6_grant_batch'),current_setting('test.p6_owner')),
  '22023',null,'an approved but unsigned grant cannot be consumed');
select is((select count(*)::integer from atum.agent_receipts
  where session_id=current_setting('test.p6_session')::uuid),2,'unsigned refusal leaves no receipt behind');

insert into atum.execution_request_signing_keys(key_id,public_key,state)
values('p6-runtime-key',decode(repeat('85',32),'hex'),'active');
update atum.device_installations set execution_request_signing_key_id='p6-runtime-key'
  where id=current_setting('test.p6_installation')::uuid;
select set_config('test.p6_grant_canonical',atum.get_agent_grant_for_signing(
  current_setting('test.p6_unsigned_grant')::uuid,'p6-runtime-key')->>'canonical_grant_request',true);
select ok(atum.store_agent_grant_signature(current_setting('test.p6_unsigned_grant')::uuid,
  'p6-runtime-key',current_setting('test.p6_grant_canonical'),repeat('A',86)),
  'the authority signs the exact approved grant bytes');
select set_config('test.p6_grant_delivery',atum.get_agent_grant_delivery(
  decode(repeat('75',32),'hex'),current_setting('test.p6_unsigned_grant')::uuid,'runtime-boot-2',
  current_setting('test.p6_token_2')::uuid,2,array[current_setting('test.p6_owner')::uuid])::text,true);
select is(current_setting('test.p6_grant_delivery')::jsonb->>'profile','atum.agent-grant-delivery/1',
  'a live signed grant uses the dedicated executable-authority profile');
select is(convert_from(decode(
    replace(replace(current_setting('test.p6_grant_delivery')::jsonb
      ->>'grant_request_canonical_base64url','-','+'),'_','/')
      ||repeat('=',(4-length(current_setting('test.p6_grant_delivery')::jsonb
        ->>'grant_request_canonical_base64url')%4)%4),'base64'),'UTF8'),
  current_setting('test.p6_grant_canonical'),
  'base64url delivery decodes to the exact PostgreSQL-authored signed UTF-8 bytes');
select ok(current_setting('test.p6_grant_delivery')::jsonb->>'grant_request_key_id'='p6-runtime-key'
    and current_setting('test.p6_grant_delivery')::jsonb->>'grant_request_signature'=repeat('A',86),
  'delivery preserves the complete signature pair without exposing table access');
select ok((select bool_and((select count(*) from jsonb_object_keys(grant_ack))=3
    and grant_ack ?& array['grant_id','state','expires_at'])
  from jsonb_array_elements(atum.agent_grants_for_ack(
    current_setting('test.p6_session')::uuid)) grant_ack),
  'ordinary session acknowledgements expose lifecycle metadata only');
select throws_ok(format(
  'select atum.get_agent_grant_delivery(decode(repeat(''75'',32),''hex''),%L::uuid,''runtime-boot-2'',%L::uuid,2,array[%L::uuid])',
  current_setting('test.p6_unsigned_grant'),gen_random_uuid(),current_setting('test.p6_owner')),
  '40001',null,'delivery rejects a wrong lease before inspecting grant state');
select throws_ok(format(
  'select atum.get_agent_grant_delivery(decode(repeat(''75'',32),''hex''),%L::uuid,''runtime-boot-2'',%L::uuid,2,array[%L::uuid])',
  gen_random_uuid(),current_setting('test.p6_token_2'),current_setting('test.p6_owner')),
  '22023','invalid_payload','delivery does not disclose a foreign or nonexistent grant');
select set_config('test.p6_grant_report',atum.record_agent_receipts(
  decode(repeat('75',32),'hex'),current_setting('test.p6_session')::uuid,'runtime-boot-2',
  current_setting('test.p6_token_2')::uuid,2,current_setting('test.p6_grant_batch')::jsonb,
  array[current_setting('test.p6_owner')::uuid])::text,true);
select is((current_setting('test.p6_grant_report')::jsonb->>'accepted_through_sequence')::integer,3,
  'a signed grant and its receipt commit together');
select is((select state from atum.agent_action_grants
  where id=current_setting('test.p6_unsigned_grant')::uuid),'consumed','the signed grant becomes single-use consumed authority');
select ok((select consumed_receipt_id=(select id from atum.agent_receipts
  where grant_id=current_setting('test.p6_unsigned_grant')::uuid)
  from atum.agent_action_grants where id=current_setting('test.p6_unsigned_grant')::uuid),
  'the grant points back to the exact consuming receipt through the immediate FK');
select is(atum.consume_agent_grant(decode(repeat('75',32),'hex'),current_setting('test.p6_session')::uuid,
  'runtime-boot-2',current_setting('test.p6_token_2')::uuid,2,
  current_setting('test.p6_unsigned_grant')::uuid,(select id from atum.agent_receipts
    where grant_id=current_setting('test.p6_unsigned_grant')::uuid),
  array[current_setting('test.p6_owner')::uuid])->>'replayed','true',
  'the private consumption transition is idempotent only for the same receipt');

select set_config('test.p6_stop_proposal',atum.propose_agent_grant(
  decode(repeat('75',32),'hex'),current_setting('test.p6_session')::uuid,'runtime-boot-2',
  current_setting('test.p6_token_2')::uuid,2,current_setting('test.p6_request_a')::uuid,
  decode(repeat('86',32),'hex'),'Move archive','mv cache archive','shell','{}',false,null,true,true,600,
  array[current_setting('test.p6_owner')::uuid])::text,true);
select set_config('test.p6_stop_grant',current_setting('test.p6_stop_proposal')::jsonb->>'grant_id',true);
select set_config('test.p6_stop_decision',atum.approve_agent_grant(
  current_setting('test.p6_owner')::uuid,current_setting('test.p6_stop_grant')::uuid,'approve')::text,true);
select set_config('test.p6_stop_canonical',atum.get_agent_grant_for_signing(
  current_setting('test.p6_stop_grant')::uuid,'p6-runtime-key')->>'canonical_grant_request',true);
select ok(atum.store_agent_grant_signature(current_setting('test.p6_stop_grant')::uuid,
  'p6-runtime-key',current_setting('test.p6_stop_canonical'),repeat('A',86)),
  'the stop fixture retains signed child authority before termination');

select set_config('test.p6_action_app',gen_random_uuid()::text,true);
select set_config('test.p6_action_version',gen_random_uuid()::text,true);
insert into atum.apps(id,slug,display_name,verification_tier)
values(current_setting('test.p6_action_app')::uuid,'p6-fence-probe','P6 Fence Probe','unverified');
insert into atum.app_versions(
  id,app_id,version,runtime_kind,protocol_version,config_digest,status,
  conformance_status,conformance_evidence_digest
) values(
  current_setting('test.p6_action_version')::uuid,current_setting('test.p6_action_app')::uuid,
  '0.7.7','internal',0,repeat('9',64),'approved','passed',repeat('8',64)
);
insert into atum.app_version_action_capabilities(
  app_version_id,app_id,action_kind,action_domain,executor_kind,policy_expires_at
) values(
  current_setting('test.p6_action_version')::uuid,current_setting('test.p6_action_app')::uuid,
  'machine.p6.fence','machine','device',now()+interval '1 day'
);
update atum.apps set active_version_id=current_setting('test.p6_action_version')::uuid,
  status='active',disabled_reason=null where id=current_setting('test.p6_action_app')::uuid;
select set_config('test.p6_action_conversation',atum.ensure_user_specialist_conversation(
  current_setting('test.p6_owner')::uuid,'p6-fence-probe','P6 Fence Probe')::text,true);
select set_config('test.p6_action_message',gen_random_uuid()::text,true);
insert into atum.messages(id,conversation_id,sender_type,sender_id,content) values(
  current_setting('test.p6_action_message')::uuid,current_setting('test.p6_action_conversation')::uuid,
  'user',current_setting('test.p6_owner'),'run the session-bound action'
);
select set_config('test.p6_action_join',atum.open_or_join_agent_session(
  current_setting('test.p6_owner')::uuid,current_setting('test.p6_installation')::uuid,
  current_setting('test.p6_action_message')::uuid,'en-US')::text,true);
select is(current_setting('test.p6_action_join')::jsonb->>'session_id',current_setting('test.p6_session'),
  'a specialist action message joins the existing agent session as a third request');
select set_config('test.p6_action_job',(select id::text from atum.claim_specialist_turn_job(
  current_setting('test.p6_action_message')::uuid,'p6-fence-probe',300)),true);
select set_config('test.p6_action_job_lease',(select lease_token::text from atum.specialist_turn_jobs
  where id=current_setting('test.p6_action_job')::uuid),true);
select atum.persist_specialist_turn_reply(
  current_setting('test.p6_action_job')::uuid,current_setting('test.p6_action_job_lease')::uuid,
  gen_random_uuid(),'approve the child action',null,'[]'::jsonb
);
select set_config('test.p6_action_proposal',(atum.create_action_proposal(
  current_setting('test.p6_action_job')::uuid,
  jsonb_build_object('action_id','p6-child-1','kind','machine.p6.fence','summary','Run child',
    'details','[]'::jsonb,'params',jsonb_build_object('task','child'),
    'risk',jsonb_build_object('domain','machine','reversible',true,'cancellable',true),
    'expires_at',now()+interval '15 minutes'),repeat('7',64),'en-US','[]'::jsonb,'[]'::jsonb
)->>'proposal_id'),true);
select is(atum.decide_action_proposal(current_setting('test.p6_owner')::uuid,
  current_setting('test.p6_action_proposal')::uuid,'approve')->>'state','queued',
  'the ordinary product path queues the device execution');
select set_config('test.p6_child_execution',(select id::text from atum.action_executions
  where proposal_id=current_setting('test.p6_action_proposal')::uuid),true);
select is((select agent_session_id::text from atum.action_executions
  where id=current_setting('test.p6_child_execution')::uuid),current_setting('test.p6_session'),
  'the insert trigger stamps the execution whose source message is a session request');
select is((select count(*)::integer from atum.agent_session_events
  where session_id=current_setting('test.p6_session')::uuid and event_type='child_bound'
    and details->>'execution_id'=current_setting('test.p6_child_execution')),1,
  'the server-written child binding is audited once');
select throws_ok(format('update atum.action_executions set agent_session_id=null where id=%L::uuid',
  current_setting('test.p6_child_execution')),'22023',null,
  'a stamped execution can never be detached from its session');
select ok(atum.store_execution_request_signature(current_setting('test.p6_child_execution')::uuid,
  'p6-runtime-key',(select execution_request::text from atum.action_executions
    where id=current_setting('test.p6_child_execution')::uuid),repeat('A',86)),
  'the normal isolated authority signs the stamped child request');
select set_config('test.p6_child_claim',atum.claim_device_execution(
  decode(repeat('75',32),'hex'),'p6-child-boot',array['machine.p6.fence'],'0.7.7',
  array[current_setting('test.p6_owner')::uuid])::text,true);
select is(current_setting('test.p6_child_claim')::jsonb->>'result','claimed',
  'a live session child remains claimable through the ordinary device route');
select set_config('test.p6_child_lease_token',current_setting('test.p6_child_claim')::jsonb#>>'{execution,lease_token}',true);
select set_config('test.p6_child_lease_fence',current_setting('test.p6_child_claim')::jsonb#>>'{execution,lease_fence}',true);
update atum.agent_session_leases set claimed_at=now()-interval '2 minutes',
  lease_expires_at=now()-interval '1 minute'
  where session_id=current_setting('test.p6_session')::uuid and state='active';
select is(atum.claim_device_execution(
  decode(repeat('75',32),'hex'),'p6-child-boot',array['machine.p6.fence'],'0.7.7',
  array[current_setting('test.p6_owner')::uuid])->>'result','none',
  'F1 blocks the no-insert re-attach path after the parent session lapses');
select throws_ok(format(
  'select atum.renew_device_execution(decode(repeat(''75'',32),''hex''),%L::uuid,''p6-child-boot'',%L::uuid,%L::bigint,now(),array[%L::uuid])',
  current_setting('test.p6_child_execution'),current_setting('test.p6_child_lease_token'),
  current_setting('test.p6_child_lease_fence'),current_setting('test.p6_owner')),
  '40001',null,'F2 blocks renewal while the child attempt itself is still live');
select throws_ok(format(
  'insert into atum.action_execution_attempts(execution_id,lease_fence,device_installation_id,boot_id,lease_token,lease_expires_at) values(%L::uuid,%L::bigint+1,%L::uuid,''future-path'',gen_random_uuid(),now()+interval ''1 minute'')',
  current_setting('test.p6_child_execution'),current_setting('test.p6_child_lease_fence'),
  current_setting('test.p6_installation')),
  '40001',null,'F3 rejects a new attempt even if a future selector forgets the parent-session fence');
select set_config('test.p6_lapse_observed',atum.list_agent_sessions(
  current_setting('test.p6_owner')::uuid,20)::text,true);
select is((select state||':'||terminal_reason from atum.agent_sessions
  where id=current_setting('test.p6_session')::uuid),'expired:lease_expired',
  'owner observation terminalizes the lapsed session with its durable reason');
select is((select state from atum.action_executions
  where id=current_setting('test.p6_child_execution')::uuid),'revoked',
  'observing a lapsed session synchronously revokes its in-flight child');
select ok(exists(select 1 from atum.action_receipts
  where execution_id=current_setting('test.p6_child_execution')::uuid
    and failure->>'code'='session_terminated'),
  'lapse observation mints the child receipt of record before the lease path disappears');
select ok((select state='revoked' from atum.agent_action_grants
    where id=current_setting('test.p6_stop_grant')::uuid)
  and not exists(select 1 from jsonb_array_elements(atum.agent_grants_for_ack(
      current_setting('test.p6_session')::uuid)) grant_ack
    where grant_ack->>'grant_id'=current_setting('test.p6_stop_grant')
      and grant_ack ? 'grant_request_signature'),
  'terminal grants retain evidence internally but no longer emit executable signatures');
select ok(not exists(select 1 from atum.agent_session_requests
    where session_id=current_setting('test.p6_session')::uuid and closed_at is null),
  'lapse observation closes every pending owner request in the same transaction');
select set_config('test.p6_stop',atum.stop_agent_session(
  current_setting('test.p6_owner')::uuid,current_setting('test.p6_session')::uuid)::text,true);
select is(current_setting('test.p6_stop')::jsonb->>'session_state','expired',
  'owner stop is idempotent after observation already terminalized the session');
select is((select state from atum.agent_session_leases where lease_token=current_setting('test.p6_token_2')::uuid),
  'closed','owner stop closes but retains the reconciliation credential');
select is((select state from atum.agent_action_grants where id=current_setting('test.p6_stop_grant')::uuid),
  'revoked','lapse cleanup revokes an already signed child grant');
select is((select state from atum.action_executions
  where id=current_setting('test.p6_child_execution')::uuid),'revoked',
  'lapse cleanup revokes the product-path child execution');
select ok(exists(select 1 from atum.action_receipts
  where execution_id=current_setting('test.p6_child_execution')::uuid
    and failure->>'code'='session_terminated'),
  'lapse cleanup mints the orphan-prevention receipt for the child');
select is((select count(*)::integer from atum.agent_session_events
  where session_id=current_setting('test.p6_session')::uuid and event_type='child_revoked'
    and details->>'execution_id'=current_setting('test.p6_child_execution')),1,
  'child revocation is visible in the session audit');
select is(atum.claim_device_execution(
  decode(repeat('75',32),'hex'),'p6-child-boot',array['machine.p6.fence'],'0.7.7',
  array[current_setting('test.p6_owner')::uuid])->>'result','none',
  'a stopped child cannot be reclaimed through the product route');
select is(atum.heartbeat_agent_session(decode(repeat('75',32),'hex'),
  current_setting('test.p6_session')::uuid,'runtime-boot-2',current_setting('test.p6_token_2')::uuid,
  2,now(),array[]::integer[],array[]::integer[],array[current_setting('test.p6_owner')::uuid])
  ->>'status','session_terminated','the closed heartbeat credential receives the durable terminal state');
select is(atum.propose_agent_grant(decode(repeat('75',32),'hex'),current_setting('test.p6_session')::uuid,
  'runtime-boot-2',current_setting('test.p6_token_2')::uuid,2,
  current_setting('test.p6_request_a')::uuid,decode(repeat('87',32),'hex'),
  'After stop','true','shell','{}',false,null,true,true,60,array[current_setting('test.p6_owner')::uuid])
  ->>'status','session_terminated',
  'stop prevents subsequent grant proposal');
select set_config('test.p6_reconcile_batch',jsonb_build_array(jsonb_build_object(
  'receipt_key','receipt-four','receipt_key_digest',repeat('88',32),'sequence',4,
  'request_id',current_setting('test.p6_request_a'),'operation','flush receipt','outcome','succeeded',
  'effect','{}'::jsonb,'resource_refs','[]'::jsonb,
  'started_at',now()+interval '2 minutes','completed_at',now()+interval '3 minutes'
))::text,true);
select set_config('test.p6_reconcile',atum.record_agent_receipts(
  decode(repeat('75',32),'hex'),current_setting('test.p6_session')::uuid,'runtime-boot-2',
  current_setting('test.p6_token_2')::uuid,2,current_setting('test.p6_reconcile_batch')::jsonb,
  array[current_setting('test.p6_owner')::uuid])::text,true);
select is((current_setting('test.p6_reconcile')::jsonb->>'accepted_through_sequence')::integer,4,
  'the exact closed lease can reconcile a trailing receipt');
select ok((select post_termination and completed_at=(select terminated_at from atum.agent_sessions
  where id=current_setting('test.p6_session')::uuid) from atum.agent_receipts
  where session_id=current_setting('test.p6_session')::uuid and sequence=4),
  'reconciliation is labeled and clamped to the authority termination instant');
select is((select sum(count)::integer from atum.rate_limits where bucket='agent-receipt:'||current_setting('test.p6_session')),3,
  'reconciliation consumes none of the live-session receipt budget');
select is(atum.settle_agent_session(decode(repeat('75',32),'hex'),current_setting('test.p6_session')::uuid,
  'runtime-boot-2',current_setting('test.p6_token_2')::uuid,2,'completed','late settle',null,
  array[current_setting('test.p6_owner')::uuid])->>'status','session_terminated',
  'a closed lease can report reconciliation but cannot settle');

select set_config('test.p6_owner_view',atum.get_agent_session_view(
  current_setting('test.p6_owner')::uuid,current_setting('test.p6_session')::uuid)::text,true);
select is(atum.get_agent_session_view(current_setting('test.p6_other')::uuid,
  current_setting('test.p6_session')::uuid),null,'a different owner cannot read the session view');
select is(current_setting('test.p6_owner_view')::jsonb->>'session_state','expired',
  'the owner view exposes the durable observed-lapse state');
select is(jsonb_array_length(current_setting('test.p6_owner_view')::jsonb->'receipts'),3,
  'the owner view keeps ordinary receipts in the execution history');
select ok(jsonb_array_length(current_setting('test.p6_owner_view')::jsonb->'reconciliation_claims')=1
  and current_setting('test.p6_owner_view')::jsonb#>>'{reconciliation_claims,0,sequence}'='4',
  'late device claims are visibly separated from ordinary execution history');
select ok((select bool_and(grant_entry ? 'command' and grant_entry ? 'effect')
    from jsonb_array_elements(current_setting('test.p6_owner_view')::jsonb->'grants') grant_entry)
  and exists(select 1 from jsonb_array_elements(
    current_setting('test.p6_owner_view')::jsonb->'grants') grant_entry
    where grant_entry->>'command'='rm -rf cache'),
  'approval history exposes exact command and structured effect as separate artifacts');
select is(current_setting('test.p6_owner_view')::jsonb#>>'{child_executions,0,state}','revoked',
  'the owner view exposes the session-bound child execution state');
select ok(exists(select 1 from jsonb_array_elements(atum.list_agent_sessions(
  current_setting('test.p6_owner')::uuid,0)) listed
  where listed->>'session_id'=current_setting('test.p6_session')),
  'the owner session list clamps a zero limit and includes the owned session');
select ok(not exists(select 1 from jsonb_array_elements(atum.list_agent_sessions(
  current_setting('test.p6_other')::uuid,50)) listed
  where listed->>'session_id'=current_setting('test.p6_session')),
  'the session list never crosses owner authority');

select set_config('test.p6_settle_message',gen_random_uuid()::text,true);
insert into atum.messages(id,conversation_id,sender_type,sender_id,content) values(
  current_setting('test.p6_settle_message')::uuid,current_setting('test.p6_conversation')::uuid,
  'user',current_setting('test.p6_owner'),'finish this cleanly'
);
select set_config('test.p6_settle_open',atum.open_or_join_agent_session(
  current_setting('test.p6_owner')::uuid,current_setting('test.p6_installation')::uuid,
  current_setting('test.p6_settle_message')::uuid,'en-US')::text,true);
select set_config('test.p6_settle_session',current_setting('test.p6_settle_open')::jsonb->>'session_id',true);
select set_config('test.p6_settle_claim',atum.claim_agent_session(
  decode(repeat('75',32),'hex'),'settle-boot','0.7.7',decode(repeat('91',32),'hex'),
  array[current_setting('test.p6_owner')::uuid])::text,true);
select is(current_setting('test.p6_settle_claim')::jsonb->>'result','claimed',
  'a new session can be claimed after the prior authority is terminal');
select set_config('test.p6_settle_token',
  current_setting('test.p6_settle_claim')::jsonb#>>'{session,session_lease_token}',true);
select set_config('test.p6_settle',atum.settle_agent_session(
  decode(repeat('75',32),'hex'),current_setting('test.p6_settle_session')::uuid,'settle-boot',
  current_setting('test.p6_settle_token')::uuid,1,'completed','all requested work completed',null,
  array[current_setting('test.p6_owner')::uuid])::text,true);
select is(current_setting('test.p6_settle')::jsonb->>'status','ok',
  'the live runtime can settle its session successfully');
select is((select state||':'||terminal_reason from atum.agent_sessions
  where id=current_setting('test.p6_settle_session')::uuid),'completed:agent_reported_complete',
  'successful settlement persists the declared terminal outcome');
select ok(current_setting('test.p6_settle')::jsonb ?& array[
  'profile','status','session_id','session_state','accepted_through_sequence','replayed',
  'lease_expires_at','hard_expires_at','next_heartbeat_seconds','grants'],
  'successful settlement returns the complete frozen v4 acknowledgement shape');
select is((select state from atum.agent_session_leases
  where session_id=current_setting('test.p6_settle_session')::uuid),'closed',
  'successful settlement closes the retained lease');

select set_config('test.p6_budget_message',gen_random_uuid()::text,true);
insert into atum.messages(id,conversation_id,sender_type,sender_id,content) values(
  current_setting('test.p6_budget_message')::uuid,current_setting('test.p6_conversation')::uuid,
  'user',current_setting('test.p6_owner'),'exercise receipt ceilings'
);
select set_config('test.p6_budget_open',atum.open_or_join_agent_session(
  current_setting('test.p6_owner')::uuid,current_setting('test.p6_installation')::uuid,
  current_setting('test.p6_budget_message')::uuid,'en-US')::text,true);
select set_config('test.p6_budget_session',current_setting('test.p6_budget_open')::jsonb->>'session_id',true);
select set_config('test.p6_budget_request',current_setting('test.p6_budget_open')::jsonb->>'request_id',true);
select set_config('test.p6_budget_claim',atum.claim_agent_session(
  decode(repeat('75',32),'hex'),'budget-boot','0.7.7',decode(repeat('92',32),'hex'),
  array[current_setting('test.p6_owner')::uuid])::text,true);
select is(current_setting('test.p6_budget_claim')::jsonb->>'result','claimed',
  'the receipt ceiling fixture begins with a live claimed session');
select set_config('test.p6_budget_token',
  current_setting('test.p6_budget_claim')::jsonb#>>'{session,session_lease_token}',true);
insert into atum.agent_receipts(
  session_id,user_id,device_installation_id,request_id,session_lease_fence,sequence,
  receipt_key_digest,receipt_request_fingerprint,operation,outcome,effect,resource_refs,
  started_at,completed_at
)
select current_setting('test.p6_budget_session')::uuid,current_setting('test.p6_owner')::uuid,
  current_setting('test.p6_installation')::uuid,current_setting('test.p6_budget_request')::uuid,1,
  sequence_value,sha256(convert_to('budget-key-'||sequence_value,'UTF8')),
  encode(sha256(convert_to('budget-fingerprint-'||sequence_value,'UTF8')),'hex'),
  'seed receipt','succeeded','{}'::jsonb,'[]'::jsonb,now(),now()
from generate_series(1,19500) sequence_value;
select is((select max(sequence)::integer from atum.agent_receipts
  where session_id=current_setting('test.p6_budget_session')::uuid),19500,
  'the soft-ceiling fixture reaches exactly 19,500 durable receipts');
select set_config('test.p6_budget_batch',(select jsonb_agg(jsonb_build_object(
  'receipt_key','budget-'||sequence_value,
  'receipt_key_digest',encode(sha256(convert_to('budget-live-'||sequence_value,'UTF8')),'hex'),
  'sequence',sequence_value,'request_id',current_setting('test.p6_budget_request'),
  'operation','cross soft ceiling','outcome','succeeded','effect','{}'::jsonb,
  'resource_refs','[]'::jsonb,'started_at',now(),'completed_at',now()
) order by sequence_value) from generate_series(19501,19532) sequence_value)::text,true);
-- Exercise refusal even when the wall clock rolls over between setup and the call.
insert into atum.rate_limits(bucket,window_start,count)
select 'agent-receipt:'||current_setting('test.p6_budget_session'),
  to_timestamp(floor(extract(epoch from statement_timestamp())/300)*300) + delta, 600
from unnest(array[interval '0',interval '5 minutes']) as windows(delta);
select set_config('test.p6_budget_limited',atum.record_agent_receipts(
  decode(repeat('75',32),'hex'),current_setting('test.p6_budget_session')::uuid,'budget-boot',
  current_setting('test.p6_budget_token')::uuid,1,current_setting('test.p6_budget_batch')::jsonb,
  array[current_setting('test.p6_owner')::uuid])::text,true);
select is(current_setting('test.p6_budget_limited')::jsonb->>'status','rate_limited',
  'the live path enforces the weighted 600-receipt window');
select ok((select state='running' from atum.agent_sessions
    where id=current_setting('test.p6_budget_session')::uuid)
  and (select max(sequence)=19500 from atum.agent_receipts
    where session_id=current_setting('test.p6_budget_session')::uuid),
  'rate limiting leaves the live session and durable sequence unchanged');
delete from atum.rate_limits where bucket='agent-receipt:'||current_setting('test.p6_budget_session');
select set_config('test.p6_budget_crossing',atum.record_agent_receipts(
  decode(repeat('75',32),'hex'),current_setting('test.p6_budget_session')::uuid,'budget-boot',
  current_setting('test.p6_budget_token')::uuid,1,current_setting('test.p6_budget_batch')::jsonb,
  array[current_setting('test.p6_owner')::uuid])::text,true);
select is(current_setting('test.p6_budget_crossing')::jsonb->>'status','receipt_budget_exhausted',
  'a valid batch crossing the 19,500 soft ceiling is accepted then terminalizes');
select ok((current_setting('test.p6_budget_crossing')::jsonb->>'accepted_through_sequence')::integer=19532
  and (select max(sequence)=19532 from atum.agent_receipts
    where session_id=current_setting('test.p6_budget_session')::uuid),
  'the soft-ceiling refusal acknowledges all 32 newly durable receipts');
select ok((select state||':'||terminal_reason='interrupted:receipt_budget_exhausted'
    from atum.agent_sessions where id=current_setting('test.p6_budget_session')::uuid)
  and (select state='closed' from atum.agent_session_leases
    where session_id=current_setting('test.p6_budget_session')::uuid),
  'soft-ceiling exhaustion closes the session authority and retained lease');
select set_config('test.p6_budget_reconcile',atum.record_agent_receipts(
  decode(repeat('75',32),'hex'),current_setting('test.p6_budget_session')::uuid,'budget-boot',
  current_setting('test.p6_budget_token')::uuid,1,jsonb_build_array(jsonb_build_object(
    'receipt_key','budget-reconcile','receipt_key_digest',repeat('93',32),'sequence',19533,
    'request_id',current_setting('test.p6_budget_request'),'operation','late observation',
    'outcome','partial','effect','{}'::jsonb,'resource_refs','[]'::jsonb,
    'started_at',now(),'completed_at',now())),array[current_setting('test.p6_owner')::uuid])::text,true);
select is((current_setting('test.p6_budget_reconcile')::jsonb->>'accepted_through_sequence')::integer,19533,
  'the retained closed lease can reconcile immediately after soft-ceiling termination');
select ok((select post_termination from atum.agent_receipts
    where session_id=current_setting('test.p6_budget_session')::uuid and sequence=19533)
  and (select sum(count)=32 from atum.rate_limits
    where bucket='agent-receipt:'||current_setting('test.p6_budget_session')),
  'post-terminal reconciliation is labeled and consumes no live rate budget');
insert into atum.agent_receipts(
  session_id,user_id,device_installation_id,request_id,session_lease_fence,sequence,
  receipt_key_digest,receipt_request_fingerprint,operation,outcome,effect,resource_refs,
  started_at,completed_at,post_termination
)
select current_setting('test.p6_budget_session')::uuid,current_setting('test.p6_owner')::uuid,
  current_setting('test.p6_installation')::uuid,current_setting('test.p6_budget_request')::uuid,1,
  sequence_value,sha256(convert_to('hard-key-'||sequence_value,'UTF8')),
  encode(sha256(convert_to('hard-fingerprint-'||sequence_value,'UTF8')),'hex'),
  'seed reconciliation','partial','{}'::jsonb,'[]'::jsonb,now(),now(),true
from generate_series(19534,20000) sequence_value;
select set_config('test.p6_budget_hard',atum.record_agent_receipts(
  decode(repeat('75',32),'hex'),current_setting('test.p6_budget_session')::uuid,'budget-boot',
  current_setting('test.p6_budget_token')::uuid,1,jsonb_build_array(jsonb_build_object(
    'receipt_key','over-hard-ceiling','receipt_key_digest',repeat('94',32),'sequence',20001,
    'request_id',current_setting('test.p6_budget_request'),'operation','over hard ceiling',
    'outcome','partial','effect','{}'::jsonb,'resource_refs','[]'::jsonb,
    'started_at',now(),'completed_at',now())),array[current_setting('test.p6_owner')::uuid])::text,true);
select ok(current_setting('test.p6_budget_hard')::jsonb->>'status'='receipt_budget_exhausted'
  and (current_setting('test.p6_budget_hard')::jsonb->>'accepted_through_sequence')::integer=20000,
  'the database refuses sequence 20,001 with the exact durable high-water mark');
select is((select count(*)::integer from atum.agent_receipts
  where session_id=current_setting('test.p6_budget_session')::uuid),20000,
  'the 20,000 hard ceiling permits no over-limit receipt write');

select set_config('test.p6_other_conversation',gen_random_uuid()::text,true);
select set_config('test.p6_other_message',gen_random_uuid()::text,true);
insert into atum.conversations(id,user_id)
values(current_setting('test.p6_other_conversation')::uuid,current_setting('test.p6_other')::uuid);
insert into atum.conversation_participants(conversation_id,participant_type,user_id,display_name)
values(current_setting('test.p6_other_conversation')::uuid,'user',current_setting('test.p6_other')::uuid,'P6 Other');
insert into atum.messages(id,conversation_id,sender_type,sender_id,content) values(
  current_setting('test.p6_other_message')::uuid,current_setting('test.p6_other_conversation')::uuid,
  'user',current_setting('test.p6_other'),'open a revocation session'
);
select set_config('test.p6_other_open',atum.open_or_join_agent_session(
  current_setting('test.p6_other')::uuid,current_setting('test.p6_other_installation')::uuid,
  current_setting('test.p6_other_message')::uuid,'en-US')::text,true);
select set_config('test.p6_other_session',current_setting('test.p6_other_open')::jsonb->>'session_id',true);
select set_config('test.p6_other_claim',atum.claim_agent_session(
  decode(repeat('76',32),'hex'),'revoke-boot','0.7.7',decode(repeat('89',32),'hex'),
  array[current_setting('test.p6_other')::uuid])::text,true);
select is(current_setting('test.p6_other_claim')::jsonb->>'result','claimed',
  'the revocation fixture begins with a live claimed session');
select set_config('test.p6_other_revoke',atum.revoke_device_installation(
  current_setting('test.p6_other')::uuid,current_setting('test.p6_other_installation')::uuid,
  'owner revoked')::text,true);
select is((select state||':'||terminal_reason from atum.agent_sessions
  where id=current_setting('test.p6_other_session')::uuid),'revoked:device_revoked',
  'device revocation terminalizes its live agent session in the same transaction');
select throws_ok(format(
  'select atum.claim_agent_session(decode(repeat(''76'',32),''hex''),''revoke-boot-2'',''0.7.7'',decode(repeat(''90'',32),''hex''),array[%L::uuid])',
  current_setting('test.p6_other')),'28000',null,
  'the revoked device can no longer claim the terminalized session');

update atum.device_credentials set state='rotated',rotated_at=now()
where credential_digest=decode(repeat('75',32),'hex');
select throws_ok(format(
  'select atum.claim_agent_session(decode(repeat(''75'',32),''hex''),''runtime-boot-3'',''0.7.7'',decode(repeat(''80'',32),''hex''),array[%L::uuid])',
  current_setting('test.p6_owner')),'28000',null,
  'rotated-credential grace never extends to agent authority');
select ok((select client_version='0.7.7' and state='online' from atum.device_installations
  where id=current_setting('test.p6_installation')::uuid),'claim updates only server-owned device presence truth');

select * from finish();
rollback;
