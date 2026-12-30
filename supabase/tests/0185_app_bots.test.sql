begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(104);

select ok((select relrowsecurity from pg_class where oid='atum_private.app_bot_turns'::regclass),'ledger has RLS');
select ok(not has_table_privilege(r,'atum_private.app_bot_turns','SELECT,INSERT,UPDATE,DELETE'),r||' has no direct ledger access') from unnest(array['anon','authenticated','service_role']) r;
select ok(has_function_privilege('service_role','atum.app_bot_turn_begin(uuid,text,text,uuid,text,text,timestamp with time zone,text,text,text,text,integer,text,text,text,bytea)','EXECUTE'),'admission is service-only');
select ok(not has_function_privilege('anon','atum.app_bot_turn_begin(uuid,text,text,uuid,text,text,timestamp with time zone,text,text,text,text,integer,text,text,text,bytea)','EXECUTE'),'anon cannot admit a turn');
select ok((select count(*)=2 from atum_private.app_bots where slug in ('moon','andy')),
  'the two linked-v1 bot rows remain seeded');
select ok((select bool_and(device_generation=1) from atum_private.app_bots),'generation starts at one');
select ok((select groups_enabled from atum_private.app_bots where slug='moon'),'Moon groups start enabled');
select ok(not (select groups_enabled from atum_private.app_bots where slug='andy'),'Andy groups start disabled');
select ok((select count(*)=2 from atum_private.app_bot_devices
  where app_id in ('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000003')
    and generation=1 and published_at is null),'Moon and Andy devices start unpublished');
select is(atum_private.app_bot_uuid8(decode(repeat('01',32),'hex'),'atum.app-bot.dm/1' || E'\n' || '00000000-0000-4000-8000-000000000002' || E'\n' || '5a1f0c2e-9b7d-4e3a-8c61-2d4f7b9e0a13')::text,'f239398d-7d67-8200-b97c-3bb555b2d484','DM UUID8 follows the published HMAC vector');
select is(atum_private.app_bot_uuid8(decode(repeat('01',32),'hex'),'atum.app-bot.memory/1' || E'\n' || '7d0f8a52-3c1e-4b8e-9a51-2f6a9d1c0b77')::text,'00e1ac95-4e7c-8a1b-9035-abc85ebf9b61','memory UUID8 follows the published HMAC vector');
select is(atum_private.app_bot_utf16_units('😀'),2,'UTF-16 accounting treats an astral character as two units');
select matches(atum_private.app_bot_envelope_fingerprint('atum.turn-memory/1','7d0f8a52-3c1e-4b8e-9a51-2f6a9d1c0b77','f239398d-7d67-8200-b97c-3bb555b2d484','ps_d8m1jfV8olDP7hdz4vw6Kn5Ts0wTfC7zE3o9J0p2QwE','88888888-8888-4888-8888-888888888888',1,'vi','Người dùng Atum','direct',false,'00e1ac95-4e7c-8a1b-9035-abc85ebf9b61'),'^[a-f0-9]{64}$','metadata envelope accepts the protocol opaque subject token');
select is(atum_private.app_bot_envelope_fingerprint('atum.turn-room/1','7d0f8a52-3c1e-4b8e-9a51-2f6a9d1c0b77','7d0f8a52-3c1e-4b8e-9a51-2f6a9d1c0b77','ps_d8m1jfV8olDP7hdz4vw6Kn5Ts0wTfC7zE3o9J0p2QwE','99999999-9999-4999-8999-999999999999',1,'vi','Người dùng Atum','mention',false,null),'db56885d332d62c4c8386d95fc319906b373583770a379510cd873c4e68b6c0b','group metadata hash matches the parsed TypeScript protocol envelope');

select set_config('ab.host',gen_random_uuid()::text,true);
select set_config('ab.instance',gen_random_uuid()::text,true);
select ok(atum.app_bot_host_add('tap',current_setting('ab.host')::uuid,repeat('a',64)),'operator adds a host credential');
select is((atum.app_bot_lease(current_setting('ab.host')::uuid,repeat('a',64),'moon',current_setting('ab.instance')::uuid,'acquire')->>'holder')::uuid,current_setting('ab.instance')::uuid,'lease names its holder');
select throws_ok(format('select atum.app_bot_lease(%L,%L,%L,%L,%L)',current_setting('ab.host'),repeat('a',64),'moon',gen_random_uuid(),'renew'),'PT409','lease_not_held','competing holder cannot renew');
select ok(atum.app_bot_device_publish(current_setting('ab.host')::uuid,repeat('a',64),'moon',current_setting('ab.instance')::uuid,1,'ATUM_APP_BOT_MOON_1',repeat('A',43),repeat('B',43)) is not null,'device publication accepts the unpadded 43-character Matrix device keys');
select is(atum.app_bot_device_publish(current_setting('ab.host')::uuid,repeat('a',64),'moon',current_setting('ab.instance')::uuid,1,'ATUM_APP_BOT_MOON_1',repeat('A',43),repeat('B',43)),(select published_at from atum_private.app_bot_devices where app_id='00000000-0000-4000-8000-000000000002' and generation=1),'device publication is idempotent');
select throws_ok(format('select atum.app_bot_device_publish(%L,%L,%L,%L,1,%L,%L,%L)',current_setting('ab.host'),repeat('a',64),'moon',current_setting('ab.instance'),'ATUM_APP_BOT_MOON_1',repeat('C',43),repeat('B',43)),'PT409','device_keys_conflict','published device keys are write-once');

insert into atum.principals(id,kind) values ('18500000-0000-4000-8000-000000000001','human'),('18500000-0000-4000-8000-000000000002','human');
insert into atum.principal_identities(issuer,subject,principal) values
 ('https://tap.example','TAP185USER','18500000-0000-4000-8000-000000000001'),
 ('https://tap.example','TAP185OTHER','18500000-0000-4000-8000-000000000002');
select is(atum.matrix_human_user_record('18500000-0000-4000-8000-000000000001','https://tap.example','TAP185USER','@tap185:atum.test')->>'replayed','false','records the first active human Matrix sender through the authority helper');
select is(atum.matrix_human_user_record('18500000-0000-4000-8000-000000000002','https://tap.example','TAP185OTHER','@tap185other:atum.test')->>'replayed','false','records the second active human Matrix sender through the authority helper');
select ok(atum.app_bot_provision('tap','moon','https://tap.example','TAP185MOON'),'operator freezes Moon MAS binding before activating it');
select is((select (x->'devices'->0->>'generation')::integer from jsonb_array_elements(atum.app_bot_host_bots(current_setting('ab.host')::uuid,repeat('a',64))->'bots') x where x->>'slug'='moon'),1,'host authority carries historical device generations for recovery');
select is((select x->>'handle' from jsonb_array_elements(atum.app_bot_catalog('18500000-0000-4000-8000-000000000001'::uuid)) x where x->>'slug'='moon'),'moon_bot','catalog returns the full SQL-owned bot descriptor');
select is(atum.app_bot_status('18500000-0000-4000-8000-000000000001'::uuid,'moon')->>'profile','atum.app-bot-status/1','status wraps bot, consent and link in its profile');
select ok(atum.app_bot_set_acceptance('tap','moon',array['18500000-0000-4000-8000-000000000001'::uuid]),'operator sets acceptance list');
select ok(atum.app_bot_set_state('tap','moon','acceptance'),'Moon enters acceptance');
select is(atum.app_bot_turn_begin(current_setting('ab.host')::uuid,repeat('a',64),'moon',current_setting('ab.instance')::uuid,'!r:atum.test','$ignored',clock_timestamp(),'@someoneelse:atum.test','D','direct','direct',1,null,null,repeat('1',64),decode(repeat('01',32),'hex'))->>'outcome','sender_not_person','non-person sender creates no row');
select is((select count(*)::integer from atum_private.app_bot_turns),0,'non-person sender wrote no ledger row');
select is(atum.app_bot_turn_begin(current_setting('ab.host')::uuid,repeat('a',64),'moon',current_setting('ab.instance')::uuid,'!r:atum.test','$starting',clock_timestamp(),'@tap185:atum.test','D','direct','direct',1,null,null,repeat('3',64),decode(repeat('01',32),'hex'))->>'outcome','needs_setup','acceptance person records consent refusal');
select is((select payer_principal from atum_private.app_bot_turns where event_id='$starting'),'18500000-0000-4000-8000-000000000001'::uuid,'payer is the resolved sender');
select throws_ok($$update atum_private.app_bot_turns set payer_principal=gen_random_uuid() where event_id='$starting'$$,'23514',null,'payer check rejects a changed payer');
select throws_ok($$update atum_private.app_bot_turns set locale='en' where event_id='$starting'$$,'23514','app_bot_turn_frozen','frozen values cannot change');
select is(atum.app_bot_turn_begin(current_setting('ab.host')::uuid,repeat('a',64),'moon',current_setting('ab.instance')::uuid,'!r:atum.test','$starting',clock_timestamp(),'@tap185:atum.test','D','direct','direct',1,null,null,repeat('3',64),decode(repeat('01',32),'hex'))->>'replay','true','same event and hash replays');
select throws_ok(format('select atum.app_bot_turn_begin(%L,%L,%L,%L,%L,%L,clock_timestamp(),%L,%L,%L,%L,1,null,null,%L,decode(%L,%L))',current_setting('ab.host'),repeat('a',64),'moon',current_setting('ab.instance'),'!r:atum.test','$starting','@tap185:atum.test','D','direct','direct',repeat('5',64),repeat('01',32),'hex'),'PT409','turn_conflict','another hash conflicts');
select is(atum.app_bot_turn_outcome('18500000-0000-4000-8000-000000000002'::uuid,'moon','!r:atum.test','$starting')->>'state','none','another person cannot inspect outcome');
select is(atum.app_bot_session_binding(current_setting('ab.host')::uuid,repeat('a',64),'moon',current_setting('ab.instance')::uuid)->>'mas_user','TAP185MOON','lease-guarded session binding exposes the private MAS identity only to the host');
insert into atum_private.app_bot_turns(id,app_id,room_id,event_id,request_hash,event_at,sender_matrix_user,sender_device,sender_principal,payer_principal,room_kind,invocation_kind,profile,dispatch_deadline,envelope_sha256,state)
values ('18500000-0000-4000-8000-000000000010','00000000-0000-4000-8000-000000000002','!r:atum.test','$deadline',repeat('d',64),clock_timestamp(),'@tap185:atum.test','D','18500000-0000-4000-8000-000000000001','18500000-0000-4000-8000-000000000001','direct','direct','atum.turn-memory/1',clock_timestamp()-interval '1 second',repeat('e',64),'dispatching');
select is(atum.app_bot_turn_attempt_begin(current_setting('ab.host')::uuid,repeat('a',64),'moon',current_setting('ab.instance')::uuid,'18500000-0000-4000-8000-000000000010','execution')->>'outcome','app_timeout','expired execution becomes a durable timeout instead of rolling back its fence');
insert into atum_private.app_bot_turns(id,app_id,room_id,event_id,request_hash,event_at,sender_matrix_user,sender_device,sender_principal,payer_principal,room_kind,invocation_kind,profile,dispatch_deadline,envelope_sha256,state)
values ('18500000-0000-4000-8000-000000000011','00000000-0000-4000-8000-000000000002','!r:atum.test','$stale-attempt',repeat('b',64),clock_timestamp(),'@tap185:atum.test','D','18500000-0000-4000-8000-000000000001','18500000-0000-4000-8000-000000000001','direct','direct','atum.turn-memory/1',clock_timestamp()+interval '1 minute',repeat('c',64),'dispatching');
insert into atum_private.app_bot_turn_attempts(turn_id,kind,attempt,deadline) values ('18500000-0000-4000-8000-000000000011','execution',1,clock_timestamp()-interval '1 second');
select is((select result_class from atum_private.app_bot_turn_attempts where turn_id='18500000-0000-4000-8000-000000000011'),null,'stale attempt starts unfinished');
select is(atum.app_bot_turn_attempt_begin(current_setting('ab.host')::uuid,repeat('a',64),'moon',current_setting('ab.instance')::uuid,'18500000-0000-4000-8000-000000000011','execution')->>'outcome','app_timeout','expired in-flight execution is reconciled before any replay');
insert into atum_private.app_bot_turns(id,app_id,room_id,event_id,request_hash,event_at,sender_matrix_user,sender_device,sender_principal,payer_principal,room_kind,invocation_kind,profile,dispatch_deadline,envelope_sha256,state,outcome_code,reply_sha256,reply_part_count,reply_part_sha256s)
values ('18500000-0000-4000-8000-000000000012','00000000-0000-4000-8000-000000000002','!r:atum.test','$retrieval',repeat('c',64),clock_timestamp(),'@tap185:atum.test','D','18500000-0000-4000-8000-000000000001','18500000-0000-4000-8000-000000000001','direct','direct','atum.turn-memory/1',clock_timestamp()-interval '1 second',repeat('d',64),'answered','reply',repeat('e',64),1,array[repeat('f',64)]);
select ok(atum.app_bot_set_retrieval('tap','moon',true),'operator can enable reviewed canonical retrieval');
select is((atum.app_bot_turn_attempt_begin(current_setting('ab.host')::uuid,repeat('a',64),'moon',current_setting('ab.instance')::uuid,'18500000-0000-4000-8000-000000000012','retrieval')->>'attempt')::integer,1,'retrieval has an independent recovery deadline after the original execution deadline');
select is((select x->>'event_id' from jsonb_array_elements(atum.app_bot_turns_unpublished(current_setting('ab.host')::uuid,repeat('a',64),'moon',current_setting('ab.instance')::uuid,clock_timestamp()-interval '1 hour')->'turns') x where x->>'turn_id'='18500000-0000-4000-8000-000000000012'),'$retrieval','unpublished recovery returns canonical hashes and frozen grant pages');
select is((select x->>'request_hash' from jsonb_array_elements(atum.app_bot_turns_unpublished(current_setting('ab.host')::uuid,repeat('a',64),'moon',current_setting('ab.instance')::uuid,clock_timestamp()-interval '1 hour')->'turns') x where x->>'turn_id'='18500000-0000-4000-8000-000000000012'),repeat('c',64),'unpublished recovery retains the frozen request hash');
select is((select x->'source'->>'sender' from jsonb_array_elements(atum.app_bot_turns_unpublished(current_setting('ab.host')::uuid,repeat('a',64),'moon',current_setting('ab.instance')::uuid,clock_timestamp()-interval '1 hour')->'turns') x where x->>'turn_id'='18500000-0000-4000-8000-000000000012'),'@tap185:atum.test','unpublished recovery retains the frozen Matrix sender');
select is((select x->'source'->>'sender_device' from jsonb_array_elements(atum.app_bot_turns_unpublished(current_setting('ab.host')::uuid,repeat('a',64),'moon',current_setting('ab.instance')::uuid,clock_timestamp()-interval '1 hour')->'turns') x where x->>'turn_id'='18500000-0000-4000-8000-000000000012'),'D','unpublished recovery retains the frozen sender device');
select is((select x->'source'->>'invocation_kind' from jsonb_array_elements(atum.app_bot_turns_unpublished(current_setting('ab.host')::uuid,repeat('a',64),'moon',current_setting('ab.instance')::uuid,clock_timestamp()-interval '1 hour')->'turns') x where x->>'turn_id'='18500000-0000-4000-8000-000000000012'),'direct','unpublished recovery retains the frozen invocation kind');
select is((select x->'source'->>'event_ts' from jsonb_array_elements(atum.app_bot_turns_unpublished(current_setting('ab.host')::uuid,repeat('a',64),'moon',current_setting('ab.instance')::uuid,clock_timestamp()-interval '1 hour')->'turns') x where x->>'turn_id'='18500000-0000-4000-8000-000000000012'),(select floor(extract(epoch from event_at)*1000)::bigint::text from atum_private.app_bot_turns where id='18500000-0000-4000-8000-000000000012'),'unpublished recovery retains source event milliseconds');
select is((select x->'grant'->>'request_hash' from jsonb_array_elements(atum.app_bot_turns_unpublished(current_setting('ab.host')::uuid,repeat('a',64),'moon',current_setting('ab.instance')::uuid,clock_timestamp()-interval '1 hour')->'turns') x where x->>'turn_id'='18500000-0000-4000-8000-000000000012'),repeat('c',64),'unpublished recovery grant repeats the frozen request hash');
select ok((select not (x ? 'text' or x ? 'message' or x ? 'quote' or x ? 'content') and not (x->'source' ? 'text') from jsonb_array_elements(atum.app_bot_turns_unpublished(current_setting('ab.host')::uuid,repeat('a',64),'moon',current_setting('ab.instance')::uuid,clock_timestamp()-interval '1 hour')->'turns') x where x->>'turn_id'='18500000-0000-4000-8000-000000000012'),'unpublished recovery hints expose frozen metadata without plaintext');
select ok(atum.app_bot_turns_purge('tap',clock_timestamp()+interval '91 days')>=1,'purge removes settled old rows');


-- The successful paths deliberately construct the existing Matrix-native link
-- lifecycle. No app_bot_turn row is inserted below: app_bot_turn_begin must
-- derive its frozen grant from the live installation, subject and receipt.
select is(atum.app_bot_turn_begin(current_setting('ab.host')::uuid,repeat('a',64),'moon',current_setting('ab.instance')::uuid,'!acceptance:atum.test','$not-selected',clock_timestamp(),'@tap185other:atum.test','D','direct','direct',1,null,null,repeat('6',64),decode(repeat('01',32),'hex'))->>'outcome','bot_starting','acceptance declines an unselected human without a row');
select is((select count(*)::integer from atum_private.app_bot_turns where event_id='$not-selected'),0,'acceptance refusal writes no canonical turn row');

insert into atum.app_versions(id,app_id,version,runtime_kind,protocol_version,config_digest,status,conformance_status,conformance_evidence_digest,conformance_checked_at,approved_at)
values ('18500000-0000-4000-8000-000000000020','00000000-0000-4000-8000-000000000002','185.tap.1','internal',2,repeat('a',64),'approved','passed',repeat('b',64),clock_timestamp(),clock_timestamp());
update atum.apps set active_version_id='18500000-0000-4000-8000-000000000020',status='active',launch_policy='linked_only',connection_required=true
where id='00000000-0000-4000-8000-000000000002';
insert into atum.app_claim_return_uris(app_id,app_version_id,return_uri)
values ('00000000-0000-4000-8000-000000000002','18500000-0000-4000-8000-000000000020','https://moon.example/linked');
select is(atum.app_bot_consent('18500000-0000-4000-8000-000000000001','moon',2,'vi')->'consent'->>'state','accepted','active sender accepts the current Moon disclosure');
select set_config('ab.link_init',(atum.matrix_issue_app_link_initiation_v2(
  '18500000-0000-4000-8000-000000000001','00000000-0000-4000-8000-000000000002','desktop',repeat('7',64),repeat('8',64),
  'http://127.0.0.1:54321/atum/app-link/'||repeat('P',43),120,1800))->>'initiation_id',true);
select is(atum.bind_app_link_initiation_v2(repeat('7',64),repeat('8',64),true)->>'principal','18500000-0000-4000-8000-000000000001','provider bind preserves the first human principal');
select set_config('ab.link_claim',(atum.create_bound_app_claim(
  '00000000-0000-4000-8000-000000000002','18500000-0000-4000-8000-000000000020',repeat('M',43),'tap-claim-one',600,
  'https://moon.example/linked',repeat('1',64),repeat('2',64),repeat('8',64)))->>'claim_id',true);
select ok(atum.matrix_attach_app_claim(repeat('1',64),repeat('4',64)) is not null,'native return possession attaches the first provider claim');
select is(atum.matrix_confirm_app_link('18500000-0000-4000-8000-000000000001','00000000-0000-4000-8000-000000000002',current_setting('ab.link_init')::uuid,repeat('4',64))->>'replay','false','native confirmation creates the real linked installation');
select is(atum.matrix_app_connection_state('18500000-0000-4000-8000-000000000001','00000000-0000-4000-8000-000000000002')->>'readiness','pending','an undelivered lifecycle receipt keeps the link pending');

create temporary table pg_temp.ab_results(label text primary key, result jsonb not null) on commit drop;
insert into pg_temp.ab_results
select 'pending',atum.app_bot_turn_begin(current_setting('ab.host')::uuid,repeat('a',64),'moon',current_setting('ab.instance')::uuid,'!dm:atum.test','$pending',clock_timestamp(),'@tap185:atum.test','D','direct','direct',1,null,null,repeat('7',64),decode(repeat('01',32),'hex'));
select is((select result->>'outcome' from pg_temp.ab_results where label='pending'),'link_pending','a source received before lifecycle delivery is refused as pending');
select is((select result->'grant' from pg_temp.ab_results where label='pending'),'null'::jsonb,'pending source has no frozen provider grant');

update atum.app_claim_lifecycle_outbox set delivered_at=clock_timestamp()
where claim_id=current_setting('ab.link_claim')::uuid and event_type='claim.redeemed' and wire_profile='atum.app-lifecycle/2';
select is(atum.matrix_app_connection_state('18500000-0000-4000-8000-000000000001','00000000-0000-4000-8000-000000000002')->>'readiness','ready','the delivered v2 lifecycle receipt makes the real link ready');
insert into pg_temp.ab_results
select 'before_ready',atum.app_bot_turn_begin(current_setting('ab.host')::uuid,repeat('a',64),'moon',current_setting('ab.instance')::uuid,'!dm:atum.test','$sent-before-ready',clock_timestamp()-interval '1 second','@tap185:atum.test','D','direct','direct',1,null,null,repeat('8',64),decode(repeat('01',32),'hex'));
select is((select result->>'outcome' from pg_temp.ab_results where label='before_ready'),'sent_before_link','a source timestamp before delivery remains a durable refusal');

insert into pg_temp.ab_results
select 'dm',atum.app_bot_turn_begin(current_setting('ab.host')::uuid,repeat('a',64),'moon',current_setting('ab.instance')::uuid,'!dm:atum.test','$full-dm',clock_timestamp(),'@tap185:atum.test','D','direct','direct',7,null,null,repeat('9',64),decode(repeat('01',32),'hex'));
select is((select result->>'state' from pg_temp.ab_results where label='dm'),'dispatching','ready direct admission produces a full dispatch grant');
select is((select result->'grant'->>'profile' from pg_temp.ab_results where label='dm'),'atum.turn-memory/1','direct grant freezes the Moon memory profile');
select is((select result->'grant'->>'room_kind' from pg_temp.ab_results where label='dm'),'direct','direct grant freezes the direct parser kind');
select ok((select result->'grant'->>'subject_id' from pg_temp.ab_results where label='dm') ~ '^ps_[A-Za-z0-9_-]{43}$','direct grant exposes only the opaque pairwise subject token');
select is((select result->'grant'->>'envelope_sha256' from pg_temp.ab_results where label='dm'),(
  select atum_private.app_bot_envelope_fingerprint(
    t.profile,t.id,t.conversation_id,t.pairwise_subject_token,t.installation_id,t.link_epoch,t.locale,t.display_name,t.invocation_kind,
    t.quote_source is not null,t.memory_context_id)
  from atum_private.app_bot_turns t where t.id=((select result->>'turn_id' from pg_temp.ab_results where label='dm')::uuid)),'direct metadata hash equals its frozen grant vector');

select ok(atum.app_bot_set_state('tap','moon','active'),'Moon leaves acceptance after the selected-ready fixture is established');
insert into pg_temp.ab_results
select 'group-a',atum.app_bot_turn_begin(current_setting('ab.host')::uuid,repeat('a',64),'moon',current_setting('ab.instance')::uuid,'!group:atum.test','$group-a',clock_timestamp(),'@tap185:atum.test','D','group','mention',13,'explicit','$quoted',repeat('a',64),decode(repeat('01',32),'hex'));
insert into pg_temp.ab_results
select 'group-b',atum.app_bot_turn_begin(current_setting('ab.host')::uuid,repeat('a',64),'moon',current_setting('ab.instance')::uuid,'!group:atum.test','$group-b',clock_timestamp(),'@tap185other:atum.test','D','group','mention',13,'explicit','$quoted',repeat('b',64),decode(repeat('01',32),'hex'));
select is((select result->>'state' from pg_temp.ab_results where label='group-a'),'dispatching','ready group mention produces a full dispatch grant');
select is((select result->'grant'->>'profile' from pg_temp.ab_results where label='group-a'),'atum.turn-room/1','group grant freezes the room profile');
select is((select result->'grant'->>'invocation_kind' from pg_temp.ab_results where label='group-a'),'mention','group grant freezes the mention parser kind');
select is((select result->'grant'->>'quote_source' from pg_temp.ab_results where label='group-a'),'explicit','group grant freezes the quote source');
select is((select result->'grant'->>'quote_event_id' from pg_temp.ab_results where label='group-a'),'$quoted','group grant freezes the explicit quote event');
select is((select result->'grant'->>'memory_context_id' from pg_temp.ab_results where label='group-a'),null::text,'group grants have no private memory context');
select is((select result->'grant'->>'envelope_sha256' from pg_temp.ab_results where label='group-a'),(
  select atum_private.app_bot_envelope_fingerprint(
    t.profile,t.id,t.conversation_id,t.pairwise_subject_token,t.installation_id,t.link_epoch,t.locale,t.display_name,t.invocation_kind,
    t.quote_source is not null,t.memory_context_id)
  from atum_private.app_bot_turns t where t.id=((select result->>'turn_id' from pg_temp.ab_results where label='group-a')::uuid)),'group metadata hash equals its frozen grant vector');
select is((select payer_principal from atum_private.app_bot_turns where id=((select result->>'turn_id' from pg_temp.ab_results where label='group-a')::uuid)),'18500000-0000-4000-8000-000000000001'::uuid,'first group payer is its sender');
select is((select payer_principal from atum_private.app_bot_turns where id=((select result->>'turn_id' from pg_temp.ab_results where label='group-b')::uuid)),'18500000-0000-4000-8000-000000000002'::uuid,'second group payer is its own sender');

-- Fill the second sender's independent sender limit. Its missing consent is
-- intentional: rate limiting happens before consent/link admission and remains
-- per sender rather than per room or the selected first account.
insert into pg_temp.ab_results
select 'rate-'||n,atum.app_bot_turn_begin(current_setting('ab.host')::uuid,repeat('a',64),'moon',current_setting('ab.instance')::uuid,'!rate:atum.test','$rate-'||n,clock_timestamp(),'@tap185other:atum.test','D','direct','direct',1,null,null,lpad(to_hex(n),64,'a'),decode(repeat('01',32),'hex'))
from generate_series(1,29) n;
insert into pg_temp.ab_results
select 'rate-limit',atum.app_bot_turn_begin(current_setting('ab.host')::uuid,repeat('a',64),'moon',current_setting('ab.instance')::uuid,'!rate:atum.test','$rate-limit',clock_timestamp(),'@tap185other:atum.test','D','direct','direct',1,null,null,repeat('e',64),decode(repeat('01',32),'hex'));
select is((select result->>'outcome' from pg_temp.ab_results where label='rate-limit'),'rate_limited','the thirty-first sender turn is rate limited before setup or dispatch');

create temporary table pg_temp.ab_original on commit drop as
select app_version_id,installation_id,link_epoch,pairwise_subject_token,envelope_sha256
from atum_private.app_bot_turns where id=((select result->>'turn_id' from pg_temp.ab_results where label='dm')::uuid);
insert into atum.app_versions(id,app_id,version,runtime_kind,protocol_version,config_digest,status,conformance_status,conformance_evidence_digest,conformance_checked_at,approved_at)
values ('18500000-0000-4000-8000-000000000021','00000000-0000-4000-8000-000000000002','185.tap.2','internal',2,repeat('c',64),'approved','passed',repeat('d',64),clock_timestamp(),clock_timestamp());
update atum.apps set active_version_id='18500000-0000-4000-8000-000000000021' where id='00000000-0000-4000-8000-000000000002';
insert into atum.app_claim_return_uris(app_id,app_version_id,return_uri)
values ('00000000-0000-4000-8000-000000000002','18500000-0000-4000-8000-000000000021','https://moon.example/relinked');
select is(atum.matrix_member_disconnect_app_account('18500000-0000-4000-8000-000000000001','00000000-0000-4000-8000-000000000002')->>'state','unlinked','actual account disconnect starts a relink rather than mutating prior turns');
select set_config('ab.relink_init',(atum.matrix_issue_app_link_initiation_v2(
  '18500000-0000-4000-8000-000000000001','00000000-0000-4000-8000-000000000002','desktop',repeat('c',64),repeat('d',64),
  'http://127.0.0.1:54322/atum/app-link/'||repeat('Q',43),120,1800))->>'initiation_id',true);
select ok(atum.bind_app_link_initiation_v2(repeat('c',64),repeat('d',64),true) is not null,'second provider bind opens the actual relink');
select set_config('ab.relink_claim',(atum.create_bound_app_claim(
  '00000000-0000-4000-8000-000000000002','18500000-0000-4000-8000-000000000021',repeat('N',43),'tap-claim-two',600,
  'https://moon.example/relinked',repeat('5',64),repeat('6',64),repeat('d',64)))->>'claim_id',true);
select ok(atum.matrix_attach_app_claim(repeat('5',64),repeat('7',64)) is not null,'native return possession attaches the relink claim');
select is(atum.matrix_confirm_app_link('18500000-0000-4000-8000-000000000001','00000000-0000-4000-8000-000000000002',current_setting('ab.relink_init')::uuid,repeat('7',64))->>'replay','false','native confirmation creates the replacement account link');
update atum.app_claim_lifecycle_outbox set delivered_at=clock_timestamp()
where claim_id=current_setting('ab.relink_claim')::uuid and event_type='claim.redeemed' and wire_profile='atum.app-lifecycle/2';
select isnt((select app_version_id from pg_temp.ab_original),(select active_version_id from atum.apps where id='00000000-0000-4000-8000-000000000002'),'fixture advances the current approved app version after the original grant');
select isnt((select link_epoch from pg_temp.ab_original),((atum.matrix_app_connection_state('18500000-0000-4000-8000-000000000001','00000000-0000-4000-8000-000000000002')->>'link_epoch')::integer),'fixture advances the live link epoch after the original grant');
insert into pg_temp.ab_results
select 'dm-replay-after-relink',atum.app_bot_turn_begin(current_setting('ab.host')::uuid,repeat('a',64),'moon',current_setting('ab.instance')::uuid,'!dm:atum.test','$full-dm',clock_timestamp(),'@tap185:atum.test','D','direct','direct',7,null,null,repeat('9',64),decode(repeat('01',32),'hex'));
select is((select result->>'replay' from pg_temp.ab_results where label='dm-replay-after-relink'),'true','version and account changes replay the original canonical row');
select is((select app_version_id from atum_private.app_bot_turns where id=((select result->>'turn_id' from pg_temp.ab_results where label='dm')::uuid)),(select app_version_id from pg_temp.ab_original),'replay leaves the original approved-version pin unchanged');
select is((select row(installation_id,link_epoch,pairwise_subject_token,envelope_sha256) from atum_private.app_bot_turns where id=((select result->>'turn_id' from pg_temp.ab_results where label='dm')::uuid)),(select row(installation_id,link_epoch,pairwise_subject_token,envelope_sha256) from pg_temp.ab_original),'replay leaves the original account and canonical metadata pins unchanged');

insert into pg_temp.ab_results
select 'reconciling',atum.app_bot_turn_begin(current_setting('ab.host')::uuid,repeat('a',64),'moon',current_setting('ab.instance')::uuid,'!dm:atum.test','$reconciling',clock_timestamp(),'@tap185:atum.test','D','direct','direct',1,null,null,repeat('f',64),decode(repeat('01',32),'hex'));
select is(atum.app_bot_turn_attempt_begin(current_setting('ab.host')::uuid,repeat('a',64),'moon',current_setting('ab.instance')::uuid,(select (result->>'turn_id')::uuid from pg_temp.ab_results where label='reconciling'),'execution')->>'attempt','1','accepted turn receives its first real execution attempt');
select ok(atum.app_bot_turn_attempt_finish(current_setting('ab.host')::uuid,repeat('a',64),'moon',current_setting('ab.instance')::uuid,((select result->>'turn_id' from pg_temp.ab_results where label='reconciling')::uuid),'execution',1,'unknown','provider_lost'),'unknown execution result records reconciliation through the authority helper');
select ok(atum.app_bot_consent_revoke('18500000-0000-4000-8000-000000000001','moon'),'consent revocation is recorded before future admissions');
insert into pg_temp.ab_results
select 'revoked',atum.app_bot_turn_begin(current_setting('ab.host')::uuid,repeat('a',64),'moon',current_setting('ab.instance')::uuid,'!dm:atum.test','$revoked',clock_timestamp(),'@tap185:atum.test','D','direct','direct',1,null,null,repeat('0',64),decode(repeat('01',32),'hex'));
select is((select result->>'outcome' from pg_temp.ab_results where label='revoked'),'needs_setup','revoked consent blocks a new source despite a ready link');
update atum_private.app_bot_turns set created_at=clock_timestamp()-interval '101 days' where id=((select result->>'turn_id' from pg_temp.ab_results where label='reconciling')::uuid);
select ok(atum.app_bot_turns_purge('tap',clock_timestamp())>=0,'purge safely evaluates settled rows at their retention horizon');
select ok(exists(select 1 from atum_private.app_bot_turns where id=((select result->>'turn_id' from pg_temp.ab_results where label='reconciling')::uuid)),'purge retains unresolved reconciliation rows');
select ok(atum.app_bot_turn_resolve('tap',((select result->>'turn_id' from pg_temp.ab_results where label='reconciling')::uuid),'refunded'),'operator resolution closes retained reconciliation');
select ok((select reconciliation_resolution='refunded' and reconciliation_resolved_at is not null from atum_private.app_bot_turns where id=((select result->>'turn_id' from pg_temp.ab_results where label='reconciling')::uuid)),'resolution stores its durable timestamp with the resolution');
select throws_ok($$update atum_private.app_bot_turns set reconciliation_resolved_at=null where id=((select result->>'turn_id' from pg_temp.ab_results where label='reconciling')::uuid)$$,'23514',null,'resolution timestamp and value must remain paired');
select ok(atum.app_bot_turns_purge('tap',clock_timestamp()+interval '89 days')>=0,'purge evaluates resolved reconciliation against resolution time');
select ok(exists(select 1 from atum_private.app_bot_turns where id=((select result->>'turn_id' from pg_temp.ab_results where label='reconciling')::uuid)),'an old row resolved today is retained for 89 more days');
select ok(atum.app_bot_turns_purge('tap',clock_timestamp()+interval '91 days')>=1,'purge removes a resolved reconciliation row 91 days after resolution');
select ok(not exists(select 1 from atum_private.app_bot_turns where id=((select result->>'turn_id' from pg_temp.ab_results where label='reconciling')::uuid)),'resolved reconciliation row is absent after its retention horizon');
select is((select count(*)::integer from atum_private.app_bot_consents where principal='18500000-0000-4000-8000-000000000001'::uuid and app_id='00000000-0000-4000-8000-000000000002'::uuid),0,'purge removes revoked consent after its retention horizon');

select * from finish();
rollback;
