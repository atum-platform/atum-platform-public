begin;
create extension if not exists pgtap with schema extensions;
select plan(67);

-- Shape, narrow authority, and projection surface.
select has_table('atum','addressed_turn_jobs','the addressed assistant ledger exists');
select has_column('atum','message_mentions','assistant_id','mentions can name a hosted assistant');
select has_column('atum','message_mentions','target_type','mentions are target discriminated');
select has_function('atum','desktop_mention_targets',array['uuid','uuid'],'the eligible assistant roster is service-only');
select has_function('atum','desktop_enqueue_addressed_message',array['uuid','uuid','uuid','text','text','jsonb','uuid'],'the addressed enqueue RPC exists');
select ok(has_function_privilege('service_role','atum.desktop_enqueue_addressed_message(uuid,uuid,uuid,text,text,jsonb,uuid)','EXECUTE'),
  'service role may enqueue a caller-explicit addressed message');
select ok(not has_function_privilege('authenticated','atum.desktop_enqueue_addressed_message(uuid,uuid,uuid,text,text,jsonb,uuid)','EXECUTE'),
  'browser clients cannot enqueue on behalf of arbitrary actors');
select ok(not has_table_privilege('authenticated','atum.addressed_turn_jobs','SELECT'),
  'browser clients cannot read the delivery ledger');
select ok(not has_table_privilege('authenticated','atum.addressed_turn_jobs','INSERT'),
  'browser clients cannot forge delivery jobs');

-- Self-contained two-human DM, active account, and two owner-held identities.
insert into auth.users(id,instance_id,aud,role,email,encrypted_password,email_confirmed_at,
  raw_app_meta_data,raw_user_meta_data,created_at,updated_at) values
('87000000-0000-4000-8000-000000000001','00000000-0000-0000-0000-000000000000','authenticated','authenticated','s2-owner@example.test','',now(),'{}','{}',now(),now()),
('87000000-0000-4000-8000-000000000002','00000000-0000-0000-0000-000000000000','authenticated','authenticated','s2-peer@example.test','',now(),'{}','{}',now(),now()),
('87000000-0000-4000-8000-000000000003','00000000-0000-0000-0000-000000000000','authenticated','authenticated','s2-outsider@example.test','',now(),'{}','{}',now(),now()),
('87000000-0000-4000-8000-000000000004','00000000-0000-0000-0000-000000000000','authenticated','authenticated','s2-third@example.test','',now(),'{}','{}',now(),now());
insert into atum.handles(user_id,handle,display_name,assistant_name,assistant_naming_state) values
('87000000-0000-4000-8000-000000000001','s2-owner','Owner','Alpha','done'),
('87000000-0000-4000-8000-000000000002','s2-peer','Peer','Trợ lý','done'),
('87000000-0000-4000-8000-000000000003','s2-outsider','Outsider','Other','done'),
('87000000-0000-4000-8000-000000000004','s2-third','Third','Trợ lý','done');
insert into atum.account_memberships(user_id,status,email_verified) values
('87000000-0000-4000-8000-000000000001','active',true);
insert into atum.conversations(id,user_id) values
('87000000-0000-4000-8000-000000000010','87000000-0000-4000-8000-000000000001'),
('87000000-0000-4000-8000-000000000011','87000000-0000-4000-8000-000000000001');
insert into atum.conversation_participants(conversation_id,participant_type,user_id) values
('87000000-0000-4000-8000-000000000010','user','87000000-0000-4000-8000-000000000001'),
('87000000-0000-4000-8000-000000000010','user','87000000-0000-4000-8000-000000000002'),
('87000000-0000-4000-8000-000000000011','user','87000000-0000-4000-8000-000000000001'),
('87000000-0000-4000-8000-000000000011','user','87000000-0000-4000-8000-000000000002'),
('87000000-0000-4000-8000-000000000011','user','87000000-0000-4000-8000-000000000004');
insert into atum.assistants(id,owner_user_id,display_name,avatar,is_default,lifecycle_revision) values
('87000000-0000-4000-8000-0000000000a1','87000000-0000-4000-8000-000000000001','Alpha','A',false,1),
('87000000-0000-4000-8000-0000000000a2','87000000-0000-4000-8000-000000000001','Beta','B',true,1),
('87000000-0000-4000-8000-0000000000a3','87000000-0000-4000-8000-000000000003','Other','O',true,1);

select is(jsonb_array_length((atum.desktop_mention_targets('87000000-0000-4000-8000-000000000001',
  '87000000-0000-4000-8000-000000000010'))->'targets'),2,'the ordinary DM roster exposes only the owner active assistants');
select is((atum.desktop_mention_targets('87000000-0000-4000-8000-000000000001',
  '87000000-0000-4000-8000-000000000010'))->>'contract','atum.addressed-mentions/1','the roster declares its contract');
select throws_ok($$select atum.desktop_mention_targets('87000000-0000-4000-8000-000000000001','87000000-0000-4000-8000-000000000011')$$,
  '42501','forbidden','the roster does not enable group rooms');

-- Offsets are Unicode code points in trimmed content: the leading emoji is one
-- code point, so @Alpha starts at 2 and @Beta starts at 13.
select is((atum.desktop_enqueue_addressed_message('87000000-0000-4000-8000-000000000001',
  '87000000-0000-4000-8000-000000000010','87000000-0000-4000-8000-000000000020',
  '🙂 @Alpha and @Beta','en',
  '{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"assistant","id":"87000000-0000-4000-8000-0000000000a1"},"revision":1,"start_offset":2,"end_offset":8},{"target":{"type":"assistant","id":"87000000-0000-4000-8000-0000000000a2"},"revision":1,"start_offset":13,"end_offset":18}]}'::jsonb,null)->>'replayed')::boolean,
  false,'one source message atomically enqueues two distinct assistants');
select is((select count(*)::integer from atum.addressed_turn_jobs where source_message_id='87000000-0000-4000-8000-000000000020'),2,
  'two targets create two delivery jobs');
select is((select count(*)::integer from atum.message_mentions where message_id='87000000-0000-4000-8000-000000000020' and target_type='assistant'),2,
  'each selected span remains an immutable mention entity');
select is((select jsonb_array_length(metadata->'target_dispatches') from atum.messages where id='87000000-0000-4000-8000-000000000020'),2,
  'the source projects one dispatch state per target');
select is((select (metadata->'target_dispatches'->0->>'revision')::integer from atum.messages where id='87000000-0000-4000-8000-000000000020'),1,
  'the source dispatch snapshots the selected lifecycle revision');

-- The same assistant may appear more than once, while execution remains one
-- job for that target and each consent span is retained.
select is((atum.desktop_enqueue_addressed_message('87000000-0000-4000-8000-000000000001',
  '87000000-0000-4000-8000-000000000010','87000000-0000-4000-8000-000000000021','@Alpha then @Alpha','en',
  '{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"assistant","id":"87000000-0000-4000-8000-0000000000a1"},"revision":1,"start_offset":0,"end_offset":6},{"target":{"type":"assistant","id":"87000000-0000-4000-8000-0000000000a1"},"revision":1,"start_offset":12,"end_offset":18}]}'::jsonb,null)->>'replayed')::boolean,
  false,'repeated target occurrences enqueue their source once');
select is((select count(*)::integer from atum.addressed_turn_jobs where source_message_id='87000000-0000-4000-8000-000000000021'),1,
  'repeated target occurrences deduplicate paid work');
select is((select count(*)::integer from atum.message_mentions where message_id='87000000-0000-4000-8000-000000000021'),2,
  'repeated occurrences preserve both consent spans');
select is((atum.desktop_enqueue_addressed_message('87000000-0000-4000-8000-000000000001',
  '87000000-0000-4000-8000-000000000010','87000000-0000-4000-8000-000000000020',
  '🙂 @Alpha and @Beta','en',
  '{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"assistant","id":"87000000-0000-4000-8000-0000000000a1"},"revision":1,"start_offset":2,"end_offset":8},{"target":{"type":"assistant","id":"87000000-0000-4000-8000-0000000000a2"},"revision":1,"start_offset":13,"end_offset":18}]}'::jsonb,null)->>'replayed')::boolean,
  true,'identical retry replays the original source without duplicating jobs');
select throws_ok($$select atum.desktop_enqueue_addressed_message('87000000-0000-4000-8000-000000000001','87000000-0000-4000-8000-000000000010','87000000-0000-4000-8000-000000000020','changed @Alpha','en','{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"assistant","id":"87000000-0000-4000-8000-0000000000a1"},"revision":1,"start_offset":8,"end_offset":14}]}'::jsonb,null)$$,
  '23505','message_idempotency_conflict','a changed retry cannot overwrite its immutable request');
select throws_ok($$select atum.desktop_enqueue_addressed_message('87000000-0000-4000-8000-000000000001','87000000-0000-4000-8000-000000000010','87000000-0000-4000-8000-000000000022','🙂 @Alpha','en','{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"assistant","id":"87000000-0000-4000-8000-0000000000a1"},"revision":1,"start_offset":3,"end_offset":9}]}'::jsonb,null)$$,
  '22023','invalid_mention','UTF-16-style emoji offsets are rejected rather than reinterpreted');
select throws_ok($$select atum.desktop_enqueue_addressed_message('87000000-0000-4000-8000-000000000001','87000000-0000-4000-8000-000000000010','87000000-0000-4000-8000-000000000023','@Alpha','en','{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"specialist","id":"research"},"revision":1,"start_offset":0,"end_offset":6}]}'::jsonb,null)$$,
  '22023','unsupported_target','specialist targets are reserved for a future contract implementation');
select throws_ok($$select atum.desktop_enqueue_addressed_message('87000000-0000-4000-8000-000000000001','87000000-0000-4000-8000-000000000010','87000000-0000-4000-8000-000000000024','@Other','en','{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"assistant","id":"87000000-0000-4000-8000-0000000000a3"},"revision":1,"start_offset":0,"end_offset":6}]}'::jsonb,null)$$,
  '42501','assistant_not_addressable','another owner assistant cannot be addressed');
select throws_ok($$insert into atum.message_mentions(message_id,conversation_id,mentioned_agent,owner_user_id,revision,start_offset,end_offset,source_version,mention_token,target_type) values ('87000000-0000-4000-8000-000000000020','87000000-0000-4000-8000-000000000010',null,'87000000-0000-4000-8000-000000000001',1,0,1,1,'@',null)$$,
  '23514',null,'a NULL target discriminator cannot bypass the mention shape constraint');

select is((select sum(count)::integer from atum.rate_limits where bucket='mention:87000000-0000-4000-8000-000000000001'),3,
  'distinct targets consume units once; idempotent replay and rejected targets consume none');

-- Editing or recalling a source withdraws every original consent before a
-- reply can persist; no edit infers a fresh target from its text.
select is((atum.desktop_enqueue_addressed_message('87000000-0000-4000-8000-000000000001',
  '87000000-0000-4000-8000-000000000010','87000000-0000-4000-8000-000000000030','@Alpha revise','en',
  '{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"assistant","id":"87000000-0000-4000-8000-0000000000a1"},"revision":1,"start_offset":0,"end_offset":6}]}'::jsonb,null)->>'replayed')::boolean,false,'editable source is enqueued');
update atum.messages set content='edited @Beta text',version=version+1 where id='87000000-0000-4000-8000-000000000030';
select is((select status from atum.addressed_turn_jobs where source_message_id='87000000-0000-4000-8000-000000000030'),'dead_lettered',
  'editing revokes the old addressed job');
select is((select count(*)::integer from atum.addressed_turn_jobs where source_message_id='87000000-0000-4000-8000-000000000030' and assistant_id='87000000-0000-4000-8000-0000000000a2'),0,
  'editing text does not infer a new assistant job');
select is((atum.desktop_enqueue_addressed_message('87000000-0000-4000-8000-000000000001',
  '87000000-0000-4000-8000-000000000010','87000000-0000-4000-8000-000000000031','@Beta recall','en',
  '{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"assistant","id":"87000000-0000-4000-8000-0000000000a2"},"revision":1,"start_offset":0,"end_offset":5}]}'::jsonb,null)->>'replayed')::boolean,false,'recallable source is enqueued');
update atum.messages set recalled_at=now() where id='87000000-0000-4000-8000-000000000031';
select is((select status from atum.addressed_turn_jobs where source_message_id='87000000-0000-4000-8000-000000000031'),'dead_lettered',
  'recalling a source revokes its job');

select ok((select not(metadata ? 'addressed_request') and request_fingerprint ~ '^[0-9a-f]{64}$'
  from atum.messages where id='87000000-0000-4000-8000-000000000030'),
  'idempotency retains only a digest and does not disclose pre-edit content in readable metadata');
select is((atum.desktop_enqueue_addressed_message('87000000-0000-4000-8000-000000000001',
  '87000000-0000-4000-8000-000000000010','87000000-0000-4000-8000-000000000030','@Alpha revise','en',
  '{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"assistant","id":"87000000-0000-4000-8000-0000000000a1"},"revision":1,"start_offset":0,"end_offset":6}]}'::jsonb,null)->>'replayed')::boolean,true,
  'response-loss retry after an edit replays current source without restoring old content or jobs');

-- Retiring one identity must not revoke a sibling target from the same source.
select is((atum.desktop_enqueue_addressed_message('87000000-0000-4000-8000-000000000001',
  '87000000-0000-4000-8000-000000000010','87000000-0000-4000-8000-000000000040','@Alpha @Beta','en',
  '{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"assistant","id":"87000000-0000-4000-8000-0000000000a1"},"revision":1,"start_offset":0,"end_offset":6},{"target":{"type":"assistant","id":"87000000-0000-4000-8000-0000000000a2"},"revision":1,"start_offset":7,"end_offset":12}]}'::jsonb,null)->>'replayed')::boolean,false,'a two-target source is queued for selective retirement');
update atum.assistants set status='retired',lifecycle_revision=2 where id='87000000-0000-4000-8000-0000000000a1';
select is((select status from atum.addressed_turn_jobs where source_message_id='87000000-0000-4000-8000-000000000040' and assistant_id='87000000-0000-4000-8000-0000000000a1'),'dead_lettered',
  'retiring Alpha revokes Alpha only');
select is((select status from atum.addressed_turn_jobs where source_message_id='87000000-0000-4000-8000-000000000040' and assistant_id='87000000-0000-4000-8000-0000000000a2'),'pending',
  'retiring Alpha leaves Beta pending');
insert into atum.assistants(id,owner_user_id,display_name,avatar,is_default,lifecycle_revision,slug)
values ('87000000-0000-4000-8000-0000000000a4','87000000-0000-4000-8000-000000000001','Alpha','A',false,3,'alpha-replacement');
select is((select status from atum.addressed_turn_jobs where source_message_id='87000000-0000-4000-8000-000000000040' and assistant_id='87000000-0000-4000-8000-0000000000a1'),'dead_lettered',
  'a replacement assistant never resurrects withdrawn work');
select throws_ok($$select atum.desktop_enqueue_addressed_message('87000000-0000-4000-8000-000000000001','87000000-0000-4000-8000-000000000010','87000000-0000-4000-8000-000000000041','@Alpha','en','{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"assistant","id":"87000000-0000-4000-8000-0000000000a1"},"revision":1,"start_offset":0,"end_offset":6}]}'::jsonb,null)$$,
  '42501','assistant_not_addressable','a retired assistant cannot authorize new work');

-- A new block, participant removal, or account suspension permanently revokes
-- work. Clearing the external condition allows a new source, not an old job.
insert into atum.blocks(blocker_user_id,blocked_user_id) values
('87000000-0000-4000-8000-000000000001','87000000-0000-4000-8000-000000000002');
select is((select count(*)::integer from atum.addressed_turn_jobs where source_message_id='87000000-0000-4000-8000-000000000040' and status='pending'),0,
  'a peer block revokes remaining pending targets');
delete from atum.blocks where blocker_user_id='87000000-0000-4000-8000-000000000001' and blocked_user_id='87000000-0000-4000-8000-000000000002';
select is((atum.desktop_enqueue_addressed_message('87000000-0000-4000-8000-000000000001',
  '87000000-0000-4000-8000-000000000010','87000000-0000-4000-8000-000000000050','@Beta leave','en',
  '{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"assistant","id":"87000000-0000-4000-8000-0000000000a2"},"revision":1,"start_offset":0,"end_offset":5}]}'::jsonb,null)->>'replayed')::boolean,false,'unblocking permits a newly authorized source');
delete from atum.conversation_participants where conversation_id='87000000-0000-4000-8000-000000000010' and user_id='87000000-0000-4000-8000-000000000002';
select is((select status from atum.addressed_turn_jobs where source_message_id='87000000-0000-4000-8000-000000000050'),'dead_lettered',
  'leaving the DM revokes its outstanding source');
insert into atum.conversation_participants(conversation_id,participant_type,user_id) values
('87000000-0000-4000-8000-000000000010','user','87000000-0000-4000-8000-000000000002');
select is((select status from atum.addressed_turn_jobs where source_message_id='87000000-0000-4000-8000-000000000050'),'dead_lettered',
  'rejoining does not revive the old job');
select is((atum.desktop_enqueue_addressed_message('87000000-0000-4000-8000-000000000001',
  '87000000-0000-4000-8000-000000000010','87000000-0000-4000-8000-000000000051','@Beta suspend','en',
  '{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"assistant","id":"87000000-0000-4000-8000-0000000000a2"},"revision":1,"start_offset":0,"end_offset":5}]}'::jsonb,null)->>'replayed')::boolean,false,'restored membership can authorize a new source');
update atum.account_memberships set status='suspended',suspended_at=now(),suspension_reason='test suspension' where user_id='87000000-0000-4000-8000-000000000001';
select is((select status from atum.addressed_turn_jobs where source_message_id='87000000-0000-4000-8000-000000000051'),'dead_lettered',
  'account suspension revokes outstanding work');
update atum.account_memberships set status='active',suspended_at=null,suspension_reason=null where user_id='87000000-0000-4000-8000-000000000001';

-- Keep the worker protocol lease-bound and independently terminal per target.
select is((atum.desktop_enqueue_addressed_message('87000000-0000-4000-8000-000000000001',
  '87000000-0000-4000-8000-000000000010','87000000-0000-4000-8000-000000000060','@Alpha @Beta work','en',
  '{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"assistant","id":"87000000-0000-4000-8000-0000000000a4"},"revision":3,"start_offset":0,"end_offset":6},{"target":{"type":"assistant","id":"87000000-0000-4000-8000-0000000000a2"},"revision":1,"start_offset":7,"end_offset":12}]}'::jsonb,null)->>'replayed')::boolean,false,'a fresh multi-target source queues after authority recovery');
-- Older fixtures are intentionally terminalized so this assertion names this source's two leases.
update atum.addressed_turn_jobs set status='dead_lettered',lease_token=null,lease_expires_at=null,last_error_code='test_cleanup'
  where source_message_id<>'87000000-0000-4000-8000-000000000060' and status in ('pending','processing');
select is((select count(*)::integer from atum.claim_addressed_turn_jobs('87000000-0000-4000-8000-000000000001',2,30)),2,
  'one bounded worker claim returns both independently addressable targets');
select is((select count(*)::integer from atum.addressed_turn_jobs where source_message_id='87000000-0000-4000-8000-000000000060' and status='processing'),2,
  'both targets hold separate leases');
select set_config('test.s2_alpha_job',(select id::text from atum.addressed_turn_jobs where source_message_id='87000000-0000-4000-8000-000000000060' and assistant_id='87000000-0000-4000-8000-0000000000a4'),true);
select set_config('test.s2_alpha_lease',(select lease_token::text from atum.addressed_turn_jobs where id=current_setting('test.s2_alpha_job')::uuid),true);
select set_config('test.s2_beta_job',(select id::text from atum.addressed_turn_jobs where source_message_id='87000000-0000-4000-8000-000000000060' and assistant_id='87000000-0000-4000-8000-0000000000a2'),true);
select set_config('test.s2_beta_lease',(select lease_token::text from atum.addressed_turn_jobs where id=current_setting('test.s2_beta_job')::uuid),true);
select is(atum.fail_addressed_turn_job(current_setting('test.s2_alpha_job')::uuid,current_setting('test.s2_alpha_lease')::uuid,'provider_failed',true)->>'state','pending',
  'a retryable failure returns only its target to pending');
select is((select last_error_code from atum.addressed_turn_jobs where id=current_setting('test.s2_alpha_job')::uuid),'provider_failed',
  'the target failure code is retained for the sender');
select is(atum.persist_addressed_turn_reply(current_setting('test.s2_beta_job')::uuid,current_setting('test.s2_beta_lease')::uuid,
  '87000000-0000-4000-8000-000000000061','Beta answer')->>'state','completed',
  'the sibling target can complete despite Alpha failure');
select is((select sender_type from atum.messages where id='87000000-0000-4000-8000-000000000061'),'assistant',
  'a completed reply is attributed to an assistant sender');
select is((select metadata#>>'{assistant_identity,display_name}' from atum.messages where id='87000000-0000-4000-8000-000000000061'),'Beta',
  'reply metadata keeps the enqueue-time identity snapshot');
select is(atum.persist_addressed_turn_reply(current_setting('test.s2_beta_job')::uuid,gen_random_uuid(),
  '87000000-0000-4000-8000-000000000062','duplicate')->>'deduplicated','true',
  'a post-provider duplicate completion converges on the stored reply');
select is((select count(*)::integer from atum.messages where metadata->>'addressed_job_id'=current_setting('test.s2_beta_job')),1,
  'duplicate completion produces exactly one assistant reply');
update atum.addressed_turn_jobs set next_attempt_at=now()-interval '1 second' where id=current_setting('test.s2_alpha_job')::uuid;
select is((select count(*)::integer from atum.claim_addressed_turn_jobs('87000000-0000-4000-8000-000000000001',1,30)),1,
  'a retryable target obtains a fresh lease after its backoff');
select set_config('test.s2_alpha_lease',(select lease_token::text from atum.addressed_turn_jobs where id=current_setting('test.s2_alpha_job')::uuid),true);
update atum.addressed_turn_jobs set lease_expires_at=now()-interval '1 second' where id=current_setting('test.s2_alpha_job')::uuid;
select is(atum.preflight_addressed_turn_job(current_setting('test.s2_alpha_job')::uuid,current_setting('test.s2_alpha_lease')::uuid),null::jsonb,
  'an expired lease cannot preflight or invoke a target');
select is((select status from atum.addressed_turn_jobs where id=current_setting('test.s2_alpha_job')::uuid),'processing',
  'preflight leaves an expired lease for a later claimant instead of completing it');

-- The desktop projection exposes only selected attribution fields.
select is(
  atum.desktop_message_metadata_json(jsonb_build_object('assistant_identity',jsonb_build_object('id','87000000-0000-4000-8000-0000000000a2','display_name','Beta','secret','drop'),
    'target_dispatches',jsonb_build_array(jsonb_build_object('target_type','assistant','target_id','87000000-0000-4000-8000-0000000000a2','state','completed','secret','drop'))))
    #>> '{assistant_identity,secret}',null::text,'assistant identity projection drops unknown fields');
select is(
  atum.desktop_message_metadata_json(jsonb_build_object('target_dispatches',jsonb_build_array(jsonb_build_object('target_type','assistant','target_id','87000000-0000-4000-8000-0000000000a2','state','completed','secret','drop'))))
    #>> '{target_dispatches,0,secret}',null::text,'target dispatch projection drops unknown fields');
select is(
  atum.desktop_message_metadata_json(jsonb_build_object('target_dispatches',jsonb_build_array(jsonb_build_object('target_type','assistant','target_id','87000000-0000-4000-8000-0000000000a2','state','completed'))))
    #>> '{target_dispatches,0,state}','completed','target dispatch state reaches the desktop projection');

select is(jsonb_array_length(atum.desktop_message_json('87000000-0000-4000-8000-000000000020')->'metadata'->'target_dispatches'),2,
  'full message projection carries every target state through history and sync');
select is(atum.desktop_message_json('87000000-0000-4000-8000-000000000020')->'metadata'->'addressed_request',null::jsonb,
  'full message projection keeps the immutable request fingerprint input private');

-- A multi-target send at the request limit either consumes all units or none.
update atum.rate_limits set count=29 where bucket='mention:87000000-0000-4000-8000-000000000001';
select throws_ok($$select atum.desktop_enqueue_addressed_message('87000000-0000-4000-8000-000000000001',
  '87000000-0000-4000-8000-000000000010','87000000-0000-4000-8000-000000000070','@Alpha @Beta','en',
  '{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"assistant","id":"87000000-0000-4000-8000-0000000000a4"},"revision":3,"start_offset":0,"end_offset":6},{"target":{"type":"assistant","id":"87000000-0000-4000-8000-0000000000a2"},"revision":1,"start_offset":7,"end_offset":12}]}'::jsonb,null)$$,
  'P0001','rate_limited','an over-limit multi-target send fails atomically');
select is((select sum(count)::integer from atum.rate_limits where bucket='mention:87000000-0000-4000-8000-000000000001'),29,
  'partial request-rate consumption rolls back when any target exceeds the limit');
select is((select count(*)::integer from atum.messages where id='87000000-0000-4000-8000-000000000070'),0,
  'rate rejection leaves no source and no job');
select is((select metadata#>>'{mention_dispatch,state}' from atum.messages where id='87000000-0000-4000-8000-000000000040'),'dead_lettered',
  'the compatibility aggregate stays in the legacy reader vocabulary');

select * from finish();
rollback;
