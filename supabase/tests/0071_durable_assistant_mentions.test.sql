begin;
create extension if not exists pgtap with schema extensions;
select plan(29);

select has_table('atum','message_mentions','structured mention entities exist');
select has_column('atum','specialist_turn_jobs','mention_agent','canonical job machinery carries mention identity');
select has_column('atum','specialist_turn_jobs','dead_lettered_at','dead-letter timestamp exists');
select ok(not has_table_privilege('authenticated','atum.message_mentions','INSERT'),'clients cannot forge parsed entities');
select ok(has_function_privilege('authenticated','atum.enqueue_mention_message(uuid,uuid,text,text,text,uuid,integer,integer,integer,uuid)','EXECUTE'),'message path can call atomic enqueue');
select ok(not has_function_privilege('authenticated','atum.claim_mention_turn_jobs(uuid,integer,integer)','EXECUTE'),'clients cannot claim work');
select ok(exists(select 1 from pg_indexes where schemaname='atum' and indexname='specialist_turn_jobs_mention_idempotency_key'),'mention enqueue key is unique');
select ok(exists(select 1 from pg_indexes where schemaname='atum' and indexname='messages_mention_reply_provenance_key'),'reply provenance is unique');

insert into auth.users(id,email,created_at,updated_at) values
('71000000-0000-4000-8000-000000000001','mention-sender@example.test',now(),now()),
('71000000-0000-4000-8000-000000000002','mention-owner@example.test',now(),now());
-- Enroll these synthetic Atum users before specialist admission (no app link is created).
update auth.users set email_confirmed_at = now() where id in (
  '71000000-0000-4000-8000-000000000001',
  '71000000-0000-4000-8000-000000000002'
);
select atum.ensure_account_membership(id, extensions.digest(id::text, 'sha256'), null, 1)
from auth.users where id in (
  '71000000-0000-4000-8000-000000000001',
  '71000000-0000-4000-8000-000000000002'
);
insert into atum.handles(user_id,handle,display_name,assistant_name) values
('71000000-0000-4000-8000-000000000001','mention-sender','Sender','Binh Minh'),
('71000000-0000-4000-8000-000000000002','mention-owner','Owner','Binh Minh');
insert into atum.conversations(id,user_id) values('71000000-0000-4000-8000-000000000010','71000000-0000-4000-8000-000000000001');
insert into atum.conversation_participants(conversation_id,participant_type,user_id) values
('71000000-0000-4000-8000-000000000010','user','71000000-0000-4000-8000-000000000001'),
('71000000-0000-4000-8000-000000000010','user','71000000-0000-4000-8000-000000000002');

set local role authenticated;
select set_config('request.jwt.claim.sub','71000000-0000-4000-8000-000000000001',true);
select is((atum.enqueue_mention_message('71000000-0000-4000-8000-000000000020','71000000-0000-4000-8000-000000000010','@Binh Minh help','en','binh-minh','71000000-0000-4000-8000-000000000002',0,0,10,null)->>'created')::boolean,true,'atomic enqueue creates the turn');
select is((atum.enqueue_mention_message('71000000-0000-4000-8000-000000000020','71000000-0000-4000-8000-000000000010','@Binh Minh help','en','binh-minh','71000000-0000-4000-8000-000000000002',0,0,10,null)->>'created')::boolean,false,'enqueue retry is idempotent');
reset role;
select is((select count(*)::integer from atum.messages where id='71000000-0000-4000-8000-000000000020'),1,'one source message exists');
select is((select count(*)::integer from atum.message_mentions where message_id='71000000-0000-4000-8000-000000000020'),1,'one structured entity exists');
select is((select count(*)::integer from atum.specialist_turn_jobs where source_message_id='71000000-0000-4000-8000-000000000020' and mention_agent='binh-minh'),1,'one canonical job exists');
select is((select count(*)::integer from atum.claim_specialist_turn_jobs(1,150)),0,'legacy unmetered reconciler cannot claim mention work');

insert into atum.messages(id,conversation_id,sender_type,sender_id,content,metadata) values
('71000000-0000-4000-8000-000000000021','71000000-0000-4000-8000-000000000010','assistant','binh-minh','@Binh Minh loop','{}');
select is((select count(*)::integer from atum.specialist_turn_jobs where source_message_id='71000000-0000-4000-8000-000000000021'),0,'assistant-authored mention is inert');

select is((select count(*)::integer from atum.claim_mention_turn_jobs('71000000-0000-4000-8000-000000000001',1,150)),1,'member job claims');
select set_config('test.mention_job',(select id::text from atum.specialist_turn_jobs where source_message_id='71000000-0000-4000-8000-000000000020'),true);
select set_config('test.mention_lease',(select lease_token::text from atum.specialist_turn_jobs where id=current_setting('test.mention_job')::uuid),true);
select is(atum.heartbeat_mention_turn_job(current_setting('test.mention_job')::uuid,current_setting('test.mention_lease')::uuid,150),true,'lease heartbeat succeeds');
select is(atum.dead_letter_mention_turn_job(current_setting('test.mention_job')::uuid,current_setting('test.mention_lease')::uuid,'allowance_exhausted'),true,'allowance exhaustion dead-letters');
select is((select last_error_code from atum.specialist_turn_jobs where id=current_setting('test.mention_job')::uuid),'allowance_exhausted','allowance dead-letter is machine readable');
select is((select metadata#>>'{mention_dispatch,error_code}' from atum.messages where id='71000000-0000-4000-8000-000000000020'),'allowance_exhausted','client projection exposes allowance exhaustion');
select is(atum.replay_dead_lettered_mention_job(current_setting('test.mention_job')::uuid),true,'operator replay returns dead letter to pending');
select is((select operator_replay_count from atum.specialist_turn_jobs where id=current_setting('test.mention_job')::uuid),1,'operator replay is audited');

delete from atum.conversation_participants where conversation_id='71000000-0000-4000-8000-000000000010' and user_id='71000000-0000-4000-8000-000000000001';
select is((select count(*)::integer from atum.claim_mention_turn_jobs('71000000-0000-4000-8000-000000000001',1,150)),0,'membership is checked at claim time');
select is((select last_error_code from atum.specialist_turn_jobs where id=current_setting('test.mention_job')::uuid),'membership_revoked','revoked membership dead-letters');
insert into atum.conversation_participants(conversation_id,participant_type,user_id) values('71000000-0000-4000-8000-000000000010','user','71000000-0000-4000-8000-000000000001');
select is(atum.replay_dead_lettered_mention_job(current_setting('test.mention_job')::uuid),true,'membership-restored dead letter replays');
select is((select count(*)::integer from atum.claim_mention_turn_jobs('71000000-0000-4000-8000-000000000001',1,150)),1,'replayed job is claimable');
select set_config('test.mention_lease2',(select lease_token::text from atum.specialist_turn_jobs where id=current_setting('test.mention_job')::uuid),true);
select is(atum.persist_mention_turn_reply(current_setting('test.mention_job')::uuid,current_setting('test.mention_lease2')::uuid,'71000000-0000-4000-8000-000000000030','one reply')->>'state','completed','first post-provider persist completes');
-- Simulates worker death after provider completion: retry uses a new reply UUID,
-- but the provenance key converges on the already committed reply.
select is(atum.persist_mention_turn_reply(current_setting('test.mention_job')::uuid,gen_random_uuid(),'71000000-0000-4000-8000-000000000031','duplicate')->>'deduplicated','true','post-provider retry deduplicates');
select is((select count(*)::integer from atum.messages where metadata->>'mention_job_id'=current_setting('test.mention_job')),1,'worker-death retry leaves exactly one reply');

select * from finish();
rollback;
