begin;
create extension if not exists pgtap with schema extensions;
select plan(52);

select col_not_null('atum','message_mentions','source_version',
  'every mention records the source message version');
select col_not_null('atum','message_mentions','mention_token',
  'every mention records the exact consent token');

select has_function('atum','enqueue_mention_message_for',
  array['uuid','uuid','uuid','text','text','text','uuid','integer','integer','integer','uuid'],
  'caller-explicit mention enqueue exists');
select has_function('atum','fail_mention_turn_job',array['uuid','uuid','text','boolean'],
  'mention-shaped retryable failure exists');
select ok(has_function_privilege('service_role','atum.fail_mention_turn_job(uuid,uuid,text,boolean)','EXECUTE'),
  'service role can fail a mention job');
select ok(not has_function_privilege('authenticated','atum.fail_mention_turn_job(uuid,uuid,text,boolean)','EXECUTE'),
  'clients cannot fail a mention job');
select has_function('atum','desktop_enqueue_mention_message',
  array['uuid','uuid','uuid','text','text','text','uuid','integer','integer','integer','uuid'],
  'desktop mention enqueue exists');
select ok(has_function_privilege('service_role','atum.desktop_enqueue_mention_message(uuid,uuid,uuid,text,text,text,uuid,integer,integer,integer,uuid)','EXECUTE'),
  'service role can enqueue for a verified actor');
select ok(not has_function_privilege('authenticated','atum.desktop_enqueue_mention_message(uuid,uuid,uuid,text,text,text,uuid,integer,integer,integer,uuid)','EXECUTE'),
  'authenticated clients cannot enqueue for an arbitrary actor');
select ok(not has_function_privilege('authenticated','atum.enqueue_mention_message_for(uuid,uuid,uuid,text,text,text,uuid,integer,integer,integer,uuid)','EXECUTE'),
  'the shared body is not client reachable');
select ok(not has_function_privilege('service_role','atum.enqueue_mention_message_for(uuid,uuid,uuid,text,text,text,uuid,integer,integer,integer,uuid)','EXECUTE'),
  'the shared body is not service reachable either');
select ok(has_function_privilege('authenticated','atum.enqueue_mention_message(uuid,uuid,text,text,text,uuid,integer,integer,integer,uuid)','EXECUTE'),
  'the 0071 cookie-session entry point keeps its grant');

insert into auth.users(id,email,created_at,updated_at) values
('83000000-0000-4000-8000-000000000001','desk-mention-sender@example.test',now(),now()),
('83000000-0000-4000-8000-000000000002','desk-mention-peer@example.test',now(),now()),
('83000000-0000-4000-8000-000000000003','desk-mention-outsider@example.test',now(),now());
-- Enroll these synthetic Atum users before specialist admission (no app link is created).
update auth.users set email_confirmed_at = now() where id in (
  '83000000-0000-4000-8000-000000000001',
  '83000000-0000-4000-8000-000000000002',
  '83000000-0000-4000-8000-000000000003'
);
select atum.ensure_account_membership(id, extensions.digest(id::text, 'sha256'), null, 1)
from auth.users where id in (
  '83000000-0000-4000-8000-000000000001',
  '83000000-0000-4000-8000-000000000002',
  '83000000-0000-4000-8000-000000000003'
);
insert into atum.handles(user_id,handle,display_name,assistant_name) values
('83000000-0000-4000-8000-000000000001','desk-sender','Sender','Bo'),
('83000000-0000-4000-8000-000000000002','desk-peer','Peer','Bo'),
('83000000-0000-4000-8000-000000000003','desk-outsider','Outsider','Bo');
insert into atum.conversations(id,user_id) values('83000000-0000-4000-8000-000000000010','83000000-0000-4000-8000-000000000001');
insert into atum.conversation_participants(conversation_id,participant_type,user_id) values
('83000000-0000-4000-8000-000000000010','user','83000000-0000-4000-8000-000000000001'),
('83000000-0000-4000-8000-000000000010','user','83000000-0000-4000-8000-000000000002');

-- The desktop addresses the sender's own assistant: owner = actor.
select is((atum.desktop_enqueue_mention_message('83000000-0000-4000-8000-000000000001',
  '83000000-0000-4000-8000-000000000020','83000000-0000-4000-8000-000000000010','@Bo đây là ai?','vi','binh-minh',
  '83000000-0000-4000-8000-000000000001',0,0,3,null)->>'replayed')::boolean,false,'desktop enqueue creates the turn');
select is((select r#>>'{message,id}' from atum.desktop_enqueue_mention_message('83000000-0000-4000-8000-000000000001',
  '83000000-0000-4000-8000-000000000020','83000000-0000-4000-8000-000000000010','@Bo đây là ai?','vi','binh-minh',
  '83000000-0000-4000-8000-000000000001',0,0,3,null) r),'83000000-0000-4000-8000-000000000020',
  'the reply envelope carries the canonical message projection');
select is((select sender_type from atum.messages where id='83000000-0000-4000-8000-000000000020'),'user',
  'the source message is authored by the human, never the assistant');
select is((select metadata#>>'{mention_dispatch,state}' from atum.messages where id='83000000-0000-4000-8000-000000000020'),'pending',
  'the client-visible dispatch projection starts pending');
select is((select count(*)::integer from atum.specialist_turn_jobs
  where source_message_id='83000000-0000-4000-8000-000000000020' and mention_agent='binh-minh'),1,'one canonical job exists');
select is((select count(*)::integer from atum.message_mentions where message_id='83000000-0000-4000-8000-000000000020'),1,
  'one structured entity exists');
select is((select mention_token from atum.message_mentions where message_id='83000000-0000-4000-8000-000000000020'),'@Bo',
  'the exact mention token is persisted as durable consent');
select is((select source_version from atum.message_mentions where message_id='83000000-0000-4000-8000-000000000020'),1,
  'the original message version is persisted with consent');
select is((atum.desktop_enqueue_mention_message('83000000-0000-4000-8000-000000000001',
  '83000000-0000-4000-8000-000000000020','83000000-0000-4000-8000-000000000010','@Bo đây là ai?','vi','binh-minh',
  '83000000-0000-4000-8000-000000000001',0,0,3,null)->>'replayed')::boolean,true,'desktop enqueue retry is idempotent');
select is((select count(*)::integer from atum.claim_mention_turn_jobs('83000000-0000-4000-8000-000000000001',1,150)),1,
  'the enqueued job is claimable by the mentioning account');

-- The dispatch state has to survive the desktop metadata allowlist, or the
-- client can never show that the assistant is replying.
select is(
  atum.desktop_message_metadata_json(jsonb_build_object('mention_dispatch',
    jsonb_build_object('job_id','83000000-0000-4000-8000-0000000000f0','agent','binh-minh','revision',0,
      'state','pending','error_code',null,'reply_id',null,'secret','must not pass')))
  #>> '{mention_dispatch,state}', 'pending', 'the desktop metadata allowlist projects mention_dispatch');
select is(
  atum.desktop_message_metadata_json(jsonb_build_object('mention_dispatch',
    jsonb_build_object('state','pending','secret','must not pass'))) #>> '{mention_dispatch,secret}', null,
  'the allowlist still drops unknown mention keys');
select is(
  (select r#>>'{message,metadata,mention_dispatch,state}' from atum.desktop_enqueue_mention_message(
    '83000000-0000-4000-8000-000000000002','83000000-0000-4000-8000-000000000040',
    '83000000-0000-4000-8000-000000000010','@Bo xin chào','vi','binh-minh',
    '83000000-0000-4000-8000-000000000002',0,0,3,null) r),
  'pending','the enqueue envelope carries the dispatch state the client renders');

-- A retryable mention failure must not touch specialist_dispatch, which is
-- absent on a mention message and would null the NOT NULL metadata column.
select is((select count(*)::integer from atum.claim_mention_turn_jobs('83000000-0000-4000-8000-000000000002',1,150)),1,
  'the second account can claim its own mention job');
select set_config('test.mj',(select id::text from atum.specialist_turn_jobs
  where source_message_id='83000000-0000-4000-8000-000000000040'),true);
select set_config('test.ml',(select lease_token::text from atum.specialist_turn_jobs
  where id=current_setting('test.mj')::uuid),true);
select is(atum.fail_mention_turn_job(current_setting('test.mj')::uuid,current_setting('test.ml')::uuid,'provider_failed',true),
  true,'a retryable mention failure is recorded');
select is((select status from atum.specialist_turn_jobs where id=current_setting('test.mj')::uuid),'pending',
  'a retryable failure returns the job to pending instead of stranding it in processing');
select is((select metadata#>>'{mention_dispatch,state}' from atum.messages where id='83000000-0000-4000-8000-000000000040'),
  'pending','the client projection stays in a state it understands');
select is((select metadata#>>'{mention_dispatch,error_code}' from atum.messages where id='83000000-0000-4000-8000-000000000040'),
  'provider_failed','the failure reason reaches the client');

-- Both directions of a peer block revoke a queued mention before any model
-- reservation can be made; the claim path delegates to the canonical safety
-- kernel instead of recreating block joins.
insert into atum.blocks(blocker_user_id,blocked_user_id) values
  ('83000000-0000-4000-8000-000000000001','83000000-0000-4000-8000-000000000002');
select ok(atum.conversation_has_block('83000000-0000-4000-8000-000000000010','83000000-0000-4000-8000-000000000002'),
  'a sender-to-owner block is visible through the canonical conversation helper');
select is((select count(*)::integer from atum.claim_mention_turn_jobs('83000000-0000-4000-8000-000000000002',1,300)),0,
  'a blocked pending mention is never claimed');
select is((select status from atum.specialist_turn_jobs where source_message_id='83000000-0000-4000-8000-000000000040'),'failed',
  'a blocked mention reaches the terminal client state');
delete from atum.blocks where blocker_user_id='83000000-0000-4000-8000-000000000001'
  and blocked_user_id='83000000-0000-4000-8000-000000000002';
insert into atum.blocks(blocker_user_id,blocked_user_id) values
  ('83000000-0000-4000-8000-000000000002','83000000-0000-4000-8000-000000000001');
select ok(atum.conversation_has_block('83000000-0000-4000-8000-000000000010','83000000-0000-4000-8000-000000000001'),
  'an owner-to-sender block is likewise visible through the canonical helper');
delete from atum.blocks where blocker_user_id='83000000-0000-4000-8000-000000000002'
  and blocked_user_id='83000000-0000-4000-8000-000000000001';

-- A rename after enqueue is not consent withdrawal: the persisted token,
-- rather than the mutable handles row, remains authoritative.
update atum.handles set assistant_name='Đổi tên' where user_id='83000000-0000-4000-8000-000000000001';
select is((atum.persist_mention_turn_reply(
  (select id from atum.specialist_turn_jobs where source_message_id='83000000-0000-4000-8000-000000000020'),
  (select lease_token from atum.specialist_turn_jobs where source_message_id='83000000-0000-4000-8000-000000000020'),
  '83000000-0000-4000-8000-000000000050','answer')->>'state'),'completed',
  'a rename after enqueue does not revoke the persisted mention');

-- An edit after the provider response has started is consent withdrawal. The
-- final persistence gate owns the job lock, so it cannot emit the reply.
select is((atum.desktop_enqueue_mention_message('83000000-0000-4000-8000-000000000001',
  '83000000-0000-4000-8000-000000000051','83000000-0000-4000-8000-000000000010','@Đổi tên giúp nhé','vi','binh-minh',
  '83000000-0000-4000-8000-000000000001',0,0,8,null)->>'replayed')::boolean,false,'renamed custom assistant can be enqueued');
select is((select count(*)::integer from atum.claim_mention_turn_jobs('83000000-0000-4000-8000-000000000001',1,300)),1,
  'the renamed mention is claimed under one long lease');
update atum.messages set content='edited after provider start',version=version+1 where id='83000000-0000-4000-8000-000000000051';
select is((atum.persist_mention_turn_reply(
  (select id from atum.specialist_turn_jobs where source_message_id='83000000-0000-4000-8000-000000000051'),
  (select lease_token from atum.specialist_turn_jobs where source_message_id='83000000-0000-4000-8000-000000000051'),
  '83000000-0000-4000-8000-000000000052','late answer')->>'state'),'dead_lettered',
  'an edit before persistence dead-letters the reply');
select is((select count(*)::integer from atum.messages where id='83000000-0000-4000-8000-000000000052'),0,
  'a revoked mention never persists a specialist reply');

-- Authorization is re-derived from the conversation, not trusted from the caller.
select throws_ok($$select atum.desktop_enqueue_mention_message('83000000-0000-4000-8000-000000000003',
  '83000000-0000-4000-8000-000000000021','83000000-0000-4000-8000-000000000010','hi @Bo','vi','binh-minh',
  '83000000-0000-4000-8000-000000000003',0,3,6,null)$$,
  '42501','not_conversation_participant','a non-participant actor cannot enqueue');
select throws_ok($$select atum.desktop_enqueue_mention_message('83000000-0000-4000-8000-000000000001',
  '83000000-0000-4000-8000-000000000022','83000000-0000-4000-8000-000000000010','hi @Bo','vi','binh-minh',
  '83000000-0000-4000-8000-000000000003',0,3,6,null)$$,
  '42501','mention_owner_not_participant','an assistant outside the thread cannot be addressed');
select throws_ok($$select atum.desktop_enqueue_mention_message('83000000-0000-4000-8000-000000000001',
  '83000000-0000-4000-8000-000000000023','83000000-0000-4000-8000-000000000010','hi','vi','some-other-agent',
  '83000000-0000-4000-8000-000000000001',0,0,3,null)$$,
  '22023','invalid_mention','only the managed assistant alias is accepted');
select throws_ok($$select atum.desktop_enqueue_mention_message('83000000-0000-4000-8000-000000000001',
  '83000000-0000-4000-8000-000000000024','83000000-0000-4000-8000-000000000010','hi','de','binh-minh',
  '83000000-0000-4000-8000-000000000001',0,0,3,null)$$,
  '22023','invalid_mention','an unsupported locale is rejected');
select throws_ok($$select atum.desktop_enqueue_mention_message('83000000-0000-4000-8000-000000000001',
  '83000000-0000-4000-8000-000000000025','83000000-0000-4000-8000-000000000010','hi','vi','binh-minh',
  '83000000-0000-4000-8000-000000000001',0,5,5,null)$$,
  '22023','invalid_mention','an empty mention span is rejected');
select throws_ok($$select atum.desktop_enqueue_mention_message('83000000-0000-4000-8000-000000000001',
  '83000000-0000-4000-8000-000000000027','83000000-0000-4000-8000-000000000010','no marker here','vi','binh-minh',
  '83000000-0000-4000-8000-000000000001',0,0,5,null)$$,
  '22023','invalid_mention','a span that covers no @mention is rejected');
select throws_ok($$select atum.desktop_enqueue_mention_message('83000000-0000-4000-8000-000000000001',
  '83000000-0000-4000-8000-000000000028','83000000-0000-4000-8000-000000000010','@Bo hi','vi','binh-minh',
  '83000000-0000-4000-8000-000000000001',0,0,3,'83000000-0000-4000-8000-0000000000ee')$$,
  '22023','invalid_mention','a reply target outside the conversation is rejected');
select throws_ok($$select atum.desktop_enqueue_mention_message(null,
  '83000000-0000-4000-8000-000000000026','83000000-0000-4000-8000-000000000010','hi','vi','binh-minh',
  '83000000-0000-4000-8000-000000000001',0,0,3,null)$$,
  '42501','authentication_required','a null actor is rejected');

-- The cookie-session wrapper still resolves its own caller through auth.uid().
set local role authenticated;
select set_config('request.jwt.claim.sub','83000000-0000-4000-8000-000000000002',true);
select is((atum.enqueue_mention_message('83000000-0000-4000-8000-000000000030','83000000-0000-4000-8000-000000000010',
  'hello @Bo','en','binh-minh','83000000-0000-4000-8000-000000000002',0,6,9,null)->>'created')::boolean,true,
  'the authenticated wrapper still enqueues for its own caller');
reset role;
select is((select sender_id from atum.messages where id='83000000-0000-4000-8000-000000000030'),
  '83000000-0000-4000-8000-000000000002','the authenticated wrapper attributes the message to auth.uid()');

-- The desktop intentionally shows one stable product label. It can invoke
-- only the sender's own assistant; accepting @Atum for another participant
-- would make browser-style owner routing ambiguous.
select is((atum.desktop_enqueue_mention_message('83000000-0000-4000-8000-000000000001',
  '83000000-0000-4000-8000-000000000060','83000000-0000-4000-8000-000000000010','@Atum giúp tôi','vi','binh-minh',
  '83000000-0000-4000-8000-000000000001',0,0,5,null)->>'replayed')::boolean,false,
  'desktop stable @Atum label invokes the sender own assistant');
select is((select mention_token from atum.message_mentions where message_id='83000000-0000-4000-8000-000000000060'),
  '@Atum','the stable desktop label remains the exact durable consent token');
select throws_ok($$select atum.desktop_enqueue_mention_message('83000000-0000-4000-8000-000000000001',
  '83000000-0000-4000-8000-000000000061','83000000-0000-4000-8000-000000000010','@Atum giúp bạn','vi','binh-minh',
  '83000000-0000-4000-8000-000000000002',0,0,5,null)$$,
  '22023','invalid_mention','the stable label cannot select another participants assistant');

select * from finish();
rollback;
