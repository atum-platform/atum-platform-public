-- Agent home 2.3: operation-free publication admission, replay and move barrier.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

create function pg_temp.err(p_sql text) returns text language plpgsql as $fn$
declare v_state text; v_message text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_message=message_text;
  return v_state||':'||v_message;
end $fn$;

create temporary sequence unledgered_replay_sequence;
create function pg_temp.replay() returns jsonb language plpgsql as $fn$
declare v_sequence bigint:=nextval('unledgered_replay_sequence');
  v_now bigint:=floor(extract(epoch from clock_timestamp())*1000)::bigint;
begin
  return jsonb_build_object('commandId',gen_random_uuid(),'sequence',v_sequence,'issuedAt',v_now-1000,
    'expiresAt',v_now+300000,'nonce',lpad(v_sequence::text,43,'U'));
end $fn$;

select set_config('u.owner',atum.matrix_resolve_principal('https://unledgered.test/','OWNER')->>'principal',true);
select set_config('u.agent',atum.matrix_assign_agent(current_setting('u.owner')::uuid,
  'https://unledgered.test/','agent','@agent:unledgered.test')::text,true);
select atum.matrix_human_user_record(current_setting('u.owner')::uuid,'https://unledgered.test/',
  'OWNER','@owner:unledgered.test');
select set_config('u.executor','30000000-0000-4000-8000-000000000001',true);
select set_config('u.device_a','30000000-0000-4000-8000-000000000002',true);
select set_config('u.device_b','30000000-0000-4000-8000-000000000003',true);
select set_config('u.begin',atum.matrix_local_executor_begin(current_setting('u.owner')::uuid,
  current_setting('u.executor')::uuid,'enroll',current_setting('u.agent')::uuid,'MAC-UNLEDGERED-A')::text,true);
select atum.matrix_executor_finish(current_setting('u.owner')::uuid,current_setting('u.executor')::uuid,
  (current_setting('u.begin')::jsonb->>'operationId')::uuid,'UnledgeredA',clock_timestamp()+interval '1 hour');

insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
  identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
  matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state)
select current_setting('u.device_a')::uuid,current_setting('u.owner')::uuid,'Unledgered A','26.6.2',
  identity_key,atum_private.key_id(identity_key),approval_key,atum_private.key_id(approval_key),
  '@owner:unledgered.test',current_setting('u.begin')::jsonb->>'deviceId',
  'aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,array['terminal'],array['test-controller'],'active'
from (values(decode(repeat('61',91),'hex'),decode(repeat('62',91),'hex'))) keys(identity_key,approval_key);
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
  identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
  matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state)
select current_setting('u.device_b')::uuid,current_setting('u.owner')::uuid,'Unledgered B','26.6.2',
  identity_key,atum_private.key_id(identity_key),approval_key,atum_private.key_id(approval_key),
  '@owner:unledgered.test','MAC-UNLEDGERED-B','aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,
  array['terminal'],array['test-controller'],'active'
from (values(decode(repeat('71',91),'hex'),decode(repeat('72',91),'hex'))) keys(identity_key,approval_key);

select set_config('u.grant',atum.matrix_executor_lease(current_setting('u.owner')::uuid,
  jsonb_build_object('operation','acquire','executorId',current_setting('u.executor'),'protocol',2))::text,true);
select set_config('u.home',atum.matrix_agent_home_read(current_setting('u.owner')::uuid,
  current_setting('u.agent')::uuid)->>'homeId',true);
select set_config('u.signer',(select identity_key_id from atum_private.device_services
  where device_service_id=current_setting('u.device_a')::uuid),true);
select set_config('u.signer_b',(select identity_key_id from atum_private.device_services
  where device_service_id=current_setting('u.device_b')::uuid),true);

create function pg_temp.lease_fence() returns jsonb language sql as $fn$
  select jsonb_build_object('ownerUserId','@owner:unledgered.test',
    'agentPrincipal',current_setting('u.agent'),'homeId',current_setting('u.home'),
    'homeEpoch',p.home_epoch,'executorTerm',g.generation,'leaseId',l.token,
    'leaseExpiresAtPlatform',floor(extract(epoch from l.expires_at)*1000)::bigint)
  from atum_private.agent_home_placements p
  join atum_private.matrix_executor_leases l on l.agent=p.agent_principal
  join atum_private.cloud_lease_generations g on g.agent=p.agent_principal
  where p.home_id=current_setting('u.home')::uuid
$fn$;

create function pg_temp.operation_fence(p_operation uuid) returns jsonb language sql as $fn$
  select pg_temp.lease_fence()||jsonb_build_object('operation',
    jsonb_build_object('kind','invocation','id',p_operation))
$fn$;

create function pg_temp.enqueue_raw(p_kind text,p_client_key jsonb,p_outbox uuid,p_transaction jsonb,
  p_body text,p_room text,p_signer text,p_replay jsonb)
returns jsonb language sql as $fn$
  select atum.agent_home_unledgered_publication_enqueue(
    current_setting('u.owner')::uuid,current_setting('u.agent')::uuid,
    jsonb_build_object('fence',pg_temp.lease_fence(),'expectedPlacementRevision',p.placement_revision,
      'moveSerializationRevision',p.placement_revision,'outboxId',p_outbox,
      'publicationKind',p_kind,'clientKey',p_client_key,'roomId',p_room,
      'transactionId',p_transaction,'payloadSha256',encode(extensions.digest(convert_to(p_body,'UTF8'),'sha256'),'hex'),
      'payloadBytes',octet_length(convert_to(p_body,'UTF8')),'replay',p_replay),
    p_signer,true,'m.room.message',replace(encode(convert_to(p_body,'UTF8'),'base64'),E'\n',''))
  from atum_private.agent_home_placements p where p.home_id=current_setting('u.home')::uuid
$fn$;

create function pg_temp.enqueue(p_kind text,p_client_key text,p_outbox uuid,p_transaction text,p_body text)
returns jsonb language sql as $fn$
  select pg_temp.enqueue_raw(p_kind,to_jsonb(p_client_key),p_outbox,to_jsonb(p_transaction),p_body,
    '!unledgered:test',current_setting('u.signer'),pg_temp.replay())
$fn$;

create function pg_temp.enqueue_error(p_kind text,p_client_key jsonb,p_outbox uuid,p_transaction jsonb,
  p_body text,p_room text,p_signer text,p_replay jsonb) returns text language plpgsql as $fn$
declare v_state text; v_message text;
begin
  perform pg_temp.enqueue_raw(p_kind,p_client_key,p_outbox,p_transaction,p_body,p_room,p_signer,p_replay);
  return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_message=message_text;
  return v_state||':'||v_message;
end $fn$;

select is(atum.agent_home_authority_admit(current_setting('u.owner')::uuid,current_setting('u.agent')::uuid,
  'unledgered_publication',pg_temp.lease_fence(),current_setting('u.signer'),true)->>'outcome','accepted',
  'the current home lease admits an operation-free publication');
select is(atum.agent_home_authority_admit(current_setting('u.owner')::uuid,current_setting('u.agent')::uuid,
  'unledgered_publication',pg_temp.lease_fence()||jsonb_build_object('operation',
    jsonb_build_object('kind','invocation','id',gen_random_uuid())),current_setting('u.signer'),true)->>'reason',
  'wrong_operation','the unledgered fence refuses an invocation identity instead of accepting it');
select is(atum.agent_home_authority_admit(current_setting('u.owner')::uuid,current_setting('u.agent')::uuid,
  'unledgered_publication',jsonb_set(pg_temp.lease_fence(),'{homeEpoch}',
    to_jsonb((pg_temp.lease_fence()->>'homeEpoch')::bigint+1)),current_setting('u.signer'),true)->>'reason',
  'stale_home_epoch','an unledgered publication is fenced by the exact home epoch');
select is(atum.agent_home_authority_admit(current_setting('u.owner')::uuid,current_setting('u.agent')::uuid,
  'unledgered_publication',jsonb_set(pg_temp.lease_fence(),'{executorTerm}',
    to_jsonb((pg_temp.lease_fence()->>'executorTerm')::bigint+1)),current_setting('u.signer'),true)->>'reason',
  'stale_executor_term','an unledgered publication is fenced by the exact executor term');
select is(atum.agent_home_authority_admit(current_setting('u.owner')::uuid,current_setting('u.agent')::uuid,
  'unledgered_publication',jsonb_set(pg_temp.lease_fence(),'{leaseId}',to_jsonb(gen_random_uuid()::text)),
  current_setting('u.signer'),true)->>'reason','wrong_lease',
  'an unledgered publication is fenced by the exact executor lease');

select set_config('u.outbox','30000000-0000-4000-8000-000000000010',true);
select set_config('u.body','{"msgtype":"m.notice","body":"home notice"}',true);
select set_config('u.enqueue',pg_temp.enqueue('notice','desktop:notice:42',current_setting('u.outbox')::uuid,
  'home-unledgered-notice-42',current_setting('u.body'))::text,true);
select is(current_setting('u.enqueue')::jsonb->>'state','queued',
  'a notice without an invocation ID enters the fenced outbox');
select is((select operation_kind||':'||(operation_id is null)::text||':'||publication_kind||':'||client_key
  from atum_private.agent_home_publication_outbox where outbox_id=current_setting('u.outbox')::uuid),
  'unledgered:true:notice:desktop:notice:42','the row carries the closed unledgered identity and no operation ID');
select is((select executor_lease_expires_at_platform::text from atum_private.agent_home_publication_outbox
  where outbox_id=current_setting('u.outbox')::uuid),pg_temp.lease_fence()->>'leaseExpiresAtPlatform',
  'the exact executor lease expiry is retained for changed-replay detection');
select is(pg_temp.enqueue('notice','desktop:notice:42',current_setting('u.outbox')::uuid,
  'home-unledgered-notice-42',current_setting('u.body'))->>'outboxId',current_setting('u.outbox'),
  'an exact home/kind/client-key replay returns the stored receipt');
select is(pg_temp.err(format('select pg_temp.enqueue(%L,%L,%L::uuid,%L,%L)',
  'notice','desktop:notice:42',current_setting('u.outbox'),'home-unledgered-notice-42',
  '{"msgtype":"m.notice","body":"changed"}')),'PT409:agent_home_idempotency_conflict',
  'a changed replay under the scoped client key conflicts');
select is(pg_temp.enqueue_error('notice',to_jsonb('desktop:notice:42'::text),
  current_setting('u.outbox')::uuid,to_jsonb('home-unledgered-notice-42'::text),current_setting('u.body'),
  '!changed-room:test',current_setting('u.signer'),pg_temp.replay()),'PT409:agent_home_idempotency_conflict',
  'a changed room under the scoped client key conflicts');
select is(pg_temp.enqueue_error('notice',to_jsonb('desktop:notice:42'::text),
  current_setting('u.outbox')::uuid,to_jsonb('home-unledgered-notice-42'::text),current_setting('u.body'),
  '!unledgered:test',current_setting('u.signer_b'),pg_temp.replay()),'PT409:agent_home_idempotency_conflict',
  'a changed signer under the scoped client key conflicts');
select is(pg_temp.err(format('select pg_temp.enqueue(%L,%L,%L::uuid,%L,%L)',
  'answer','desktop:answer:1','30000000-0000-4000-8000-000000000011','home-unledgered-answer-1',
  '{"msgtype":"m.notice","body":"closed"}')),'22023:agent_home_invalid',
  'a publication kind outside the closed five is refused');

-- Boundary grammar: the event payload is one JSON object from 2 through 131072 bytes, and the
-- printable no-space client key is at most 255 bytes. JSON numbers do not coerce to strings.
select is(pg_temp.enqueue('notice','payload-min','30000000-0000-4000-8000-000000000030'::uuid,
  'txn-payload-min','{}')->>'state','queued','a two-byte JSON object is accepted');
select is(pg_temp.enqueue('notice','payload-max','30000000-0000-4000-8000-000000000031'::uuid,
  'txn-payload-max','{"x":"'||repeat('a',131064)||'"}')->>'state','queued',
  'a 131072-byte JSON object is accepted');
select is(pg_temp.enqueue_error('notice',to_jsonb('payload-too-large'::text),
  '30000000-0000-4000-8000-000000000032'::uuid,to_jsonb('txn-payload-too-large'::text),
  '{"x":"'||repeat('a',131065)||'"}','!unledgered:test',current_setting('u.signer'),pg_temp.replay()),
  '22023:agent_home_invalid','a 131073-byte JSON object is refused');
select is(pg_temp.enqueue('notice',repeat('k',255),'30000000-0000-4000-8000-000000000033'::uuid,
  'txn-key-255','{}')->>'state','queued','a 255-character printable client key is accepted');
select is(pg_temp.enqueue_error('notice',to_jsonb(repeat('k',256)),
  '30000000-0000-4000-8000-000000000034'::uuid,to_jsonb('txn-key-256'::text),'{}',
  '!unledgered:test',current_setting('u.signer'),pg_temp.replay()),'22023:agent_home_invalid',
  'a 256-character client key is refused');
select is(pg_temp.enqueue_error('notice',to_jsonb('has space'::text),
  '30000000-0000-4000-8000-000000000035'::uuid,to_jsonb('txn-key-space'::text),'{}',
  '!unledgered:test',current_setting('u.signer'),pg_temp.replay()),'22023:agent_home_invalid',
  'a client key containing a space is refused');
select is(pg_temp.enqueue_error('notice','7'::jsonb,
  '30000000-0000-4000-8000-000000000036'::uuid,to_jsonb('txn-key-number'::text),'{}',
  '!unledgered:test',current_setting('u.signer'),pg_temp.replay()),'22023:agent_home_invalid',
  'a numeric client key is refused instead of being text-coerced');
select is(pg_temp.enqueue_error('notice',to_jsonb('txn-number'::text),
  '30000000-0000-4000-8000-000000000037'::uuid,'7'::jsonb,'{}',
  '!unledgered:test',current_setting('u.signer'),pg_temp.replay()),'22023:agent_home_invalid',
  'a numeric transaction id is refused instead of being text-coerced');
delete from atum_private.agent_home_publication_payloads where outbox_id in (
  '30000000-0000-4000-8000-000000000030','30000000-0000-4000-8000-000000000031',
  '30000000-0000-4000-8000-000000000033');
delete from atum_private.agent_home_publication_outbox where outbox_id in (
  '30000000-0000-4000-8000-000000000030','30000000-0000-4000-8000-000000000031',
  '30000000-0000-4000-8000-000000000033');

-- A replay-admission refusal is side-effect free: neither nonce reuse nor clock skew persists an
-- outbox row or consumes the client key.
select set_config('u.fixed_replay',pg_temp.replay()::text,true);
select is(pg_temp.enqueue_raw('notice',to_jsonb('replay-source'::text),
  '30000000-0000-4000-8000-000000000040'::uuid,to_jsonb('txn-replay-source'::text),'{}',
  '!unledgered:test',current_setting('u.signer'),current_setting('u.fixed_replay')::jsonb)->>'state',
  'queued','a fresh replay tuple admits its first key');
select is(pg_temp.enqueue_raw('notice',to_jsonb('replay-reused'::text),
  '30000000-0000-4000-8000-000000000041'::uuid,to_jsonb('txn-replay-reused'::text),'{}',
  '!unledgered:test',current_setting('u.signer'),current_setting('u.fixed_replay')::jsonb)->>'reason',
  'replayed','a nonce/command/sequence reuse is refused before insert');
select is((select count(*)::text from atum_private.agent_home_publication_outbox
  where client_key='replay-reused'),'0','nonce reuse leaves no refused row and does not burn the key');
select set_config('u.future_replay',jsonb_build_object('commandId',gen_random_uuid(),'sequence',900000,
  'issuedAt',floor(extract(epoch from clock_timestamp()+interval '1 minute')*1000)::bigint,
  'expiresAt',floor(extract(epoch from clock_timestamp()+interval '2 minutes')*1000)::bigint,
  'nonce',repeat('F',43))::text,true);
select is(pg_temp.enqueue_raw('notice',to_jsonb('replay-future'::text),
  '30000000-0000-4000-8000-000000000042'::uuid,to_jsonb('txn-replay-future'::text),'{}',
  '!unledgered:test',current_setting('u.signer'),current_setting('u.future_replay')::jsonb)->>'reason',
  'signature_expired','a future-issued replay tuple is refused before insert');
select is((select count(*)::text from atum_private.agent_home_publication_outbox
  where client_key='replay-future'),'0','clock-skew refusal leaves no row and does not burn the key');
delete from atum_private.agent_home_publication_payloads
  where outbox_id='30000000-0000-4000-8000-000000000040';
delete from atum_private.agent_home_publication_outbox
  where outbox_id='30000000-0000-4000-8000-000000000040';

-- Exactly 500 nonterminal rows is the queue ceiling. The refused 501st offer and its replay tuple
-- roll back together, so a later retry is not poisoned.
insert into atum_private.agent_home_publication_outbox(outbox_id,home_id,owner_principal,agent_principal,
  home_epoch,executor_term,lease_id,operation_kind,operation_id,publication_kind,client_key,payload_bytes,
  placement_revision,executor_lease_expires_at_platform,room_id,transaction_id,payload_sha256,event_type,
  signer_key_id)
select gen_random_uuid(),current_setting('u.home')::uuid,current_setting('u.owner')::uuid,
  current_setting('u.agent')::uuid,(pg_temp.lease_fence()->>'homeEpoch')::bigint,
  (pg_temp.lease_fence()->>'executorTerm')::bigint,(pg_temp.lease_fence()->>'leaseId')::uuid,
  'unledgered',null,'notice','queue-cap:'||series.n,2,p.placement_revision,
  (pg_temp.lease_fence()->>'leaseExpiresAtPlatform')::bigint,'!unledgered:test','queue-cap:'||series.n,
  encode(extensions.digest(convert_to('{}','UTF8'),'sha256'),'hex'),'m.room.message',current_setting('u.signer')
from atum_private.agent_home_placements p
cross join lateral generate_series(1,500-(select count(*)::integer from atum_private.agent_home_publication_outbox
  where agent_principal=current_setting('u.agent')::uuid and state in ('queued','admitted','sending'))) series(n)
where p.home_id=current_setting('u.home')::uuid;
select is((select count(*)::text from atum_private.agent_home_publication_outbox
  where agent_principal=current_setting('u.agent')::uuid and state in ('queued','admitted','sending')),'500',
  'the fixture reaches exactly the 500-row nonterminal ceiling');
select is(pg_temp.enqueue_error('notice',to_jsonb('queue-overflow'::text),
  '30000000-0000-4000-8000-000000000043'::uuid,to_jsonb('txn-queue-overflow'::text),'{}',
  '!unledgered:test',current_setting('u.signer'),pg_temp.replay()),
  'PT429:agent_home_publication_queue_full','the 501st nonterminal offer is refused at the 500-row ceiling');
select is((select count(*)::text from atum_private.agent_home_publication_outbox
  where client_key='queue-overflow'),'0','queue-full refusal leaves no outbox row');
delete from atum_private.agent_home_publication_outbox where client_key like 'queue-cap:%';

-- A refused/no-event key is epoch-scoped. A later home epoch supersedes it and may publish once;
-- a published row remains active forever and can never be re-sent under that key.
select is(pg_temp.enqueue('routine_result','desktop:routine:morning-brief:2026-10-25',
  '30000000-0000-4000-8000-000000000050'::uuid,'txn-epoch-one','{}')->>'state','queued',
  'epoch one admits the deterministic routine key');
update atum_private.agent_home_publication_outbox set state='refused',refusal_reason='matrix_error'
  where outbox_id='30000000-0000-4000-8000-000000000050';
delete from atum_private.agent_home_publication_payloads
  where outbox_id='30000000-0000-4000-8000-000000000050';
update atum_private.agent_home_placements set home_epoch=2,placement_revision=2,
  epoch_committed_at=clock_timestamp(),updated_at=clock_timestamp()
  where home_id=current_setting('u.home')::uuid;
select is(pg_temp.enqueue('routine_result','desktop:routine:morning-brief:2026-10-25',
  '30000000-0000-4000-8000-000000000051'::uuid,'txn-epoch-two','{"msgtype":"m.notice"}')->>'state',
  'queued','a new epoch may reuse a key whose prior row was refused without an event');
select ok((select idempotency_superseded_at is not null from atum_private.agent_home_publication_outbox
  where outbox_id='30000000-0000-4000-8000-000000000050'),
  'the older refused row is explicitly excluded from active idempotency');
select ok((select idempotency_superseded_at is null from atum_private.agent_home_publication_outbox
  where outbox_id='30000000-0000-4000-8000-000000000051'),
  'the new epoch row owns the active home/kind/client key');
update atum_private.agent_home_publication_outbox set state='published',event_id='$epoch-two:unledgered.test',
  published_at=clock_timestamp(),refusal_reason=null
  where outbox_id='30000000-0000-4000-8000-000000000051';
delete from atum_private.agent_home_publication_payloads
  where outbox_id='30000000-0000-4000-8000-000000000051';
update atum_private.agent_home_placements set home_epoch=3,placement_revision=3,
  epoch_committed_at=clock_timestamp(),updated_at=clock_timestamp()
  where home_id=current_setting('u.home')::uuid;
select is(pg_temp.enqueue_error('routine_result',to_jsonb('desktop:routine:morning-brief:2026-10-25'::text),
  '30000000-0000-4000-8000-000000000052'::uuid,to_jsonb('txn-epoch-three'::text),'{}',
  '!unledgered:test',current_setting('u.signer'),pg_temp.replay()),'PT409:agent_home_idempotency_conflict',
  'a published key remains active across later epochs and is never re-sent');

select set_config('u.move','30000000-0000-4000-8000-000000000020',true);
select set_config('u.move_key','30000000-0000-4000-8000-000000000021',true);
select is(atum.agent_home_move_request(current_setting('u.owner')::uuid,current_setting('u.agent')::uuid,
  jsonb_build_object('moveId',current_setting('u.move'),'idempotencyKey',current_setting('u.move_key'),
    'intent','manual','target',jsonb_build_object('kind','mac','deviceServiceId',current_setting('u.device_b')),
    'expectedHomeEpoch',3,'expectedPlacementRevision',3))->>'outcome','requested',
  'the owner starts a manual move');
select set_config('u.move_outbox','30000000-0000-4000-8000-000000000022',true);
select is(pg_temp.enqueue('task_event','desktop:task:77',current_setting('u.move_outbox')::uuid,
  'home-unledgered-task-77','{"msgtype":"m.notice","body":"task changed"}')->>'state','queued',
  'the source home may enqueue an unledgered row before drain acknowledgement');
select is((select source_move_id::text from atum_private.agent_home_publication_outbox
  where outbox_id=current_setting('u.move_outbox')::uuid),current_setting('u.move'),
  'the pre-drain row is durably bound to the move');
select set_config('u.drain_operation',gen_random_uuid()::text,true);
select is(atum.agent_home_move_drain_ack(current_setting('u.owner')::uuid,current_setting('u.agent')::uuid,
  jsonb_build_object('moveId',current_setting('u.move'),'result','quiesced',
    'fence',pg_temp.operation_fence(current_setting('u.drain_operation')::uuid),
    'replay',pg_temp.replay(),'signerKeyId',current_setting('u.signer'),'signatureValid',true))->>'outcome',
  'draining','drain acknowledgement closes new unledgered publication admission');
select is(pg_temp.enqueue('task_event','desktop:task:77',current_setting('u.move_outbox')::uuid,
  'home-unledgered-task-77','{"msgtype":"m.notice","body":"task changed"}')->>'state','queued',
  'an exact pre-drain replay still returns its stored receipt');
select is(pg_temp.enqueue('group_notice','desktop:group:78','30000000-0000-4000-8000-000000000023'::uuid,
  'home-unledgered-group-78','{"msgtype":"m.notice","body":"after drain"}')->>'reason','move_in_progress',
  'a new unledgered row after drain acknowledgement is refused');
select is(pg_temp.err(format('select atum.agent_home_move_commit(%L::uuid,%L::uuid,%L::jsonb)',
  current_setting('u.owner'),current_setting('u.agent'),jsonb_build_object('moveId',current_setting('u.move'),
    'idempotencyKey',current_setting('u.move_key'),'expectedHomeEpoch',3,'expectedPlacementRevision',3)::text)),
  'PT409:agent_home_publication_in_flight','move commit counts the unledgered pre-drain row');

select set_config('u.claim',atum.agent_home_publication_claim_one(current_setting('u.move_outbox')::uuid,
  'worker-unledgered',45)::text,true);
select is(current_setting('u.claim')::jsonb#>>'{rows,0,outboxId}',current_setting('u.move_outbox'),
  'the existing worker claims the unledgered row after drain');
select set_config('u.worker_lease',current_setting('u.claim')::jsonb#>>'{rows,0,leaseToken}',true);
select is(atum.agent_home_publication_lease(current_setting('u.move_outbox')::uuid,'worker-unledgered',
  current_setting('u.worker_lease')::uuid,45)->>'outcome','sending',
  'the existing final send fence admits the pre-drain unledgered row');
select is(atum.agent_home_publication_complete(current_setting('u.move_outbox')::uuid,'worker-unledgered',
  current_setting('u.worker_lease')::uuid,'$unledgered:notice.test')->>'outcome','published',
  'the existing worker completion publishes the unledgered row');
select is((select state||':'||event_id from atum_private.agent_home_publication_outbox
  where outbox_id=current_setting('u.move_outbox')::uuid),'published:$unledgered:notice.test',
  'the terminal receipt is stored on the shared outbox row');

select * from finish();
rollback;
