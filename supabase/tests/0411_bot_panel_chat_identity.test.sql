-- 0411: the panel launch names a person exactly as the Bot API chat does (the recorded Matrix user ID), never a second identity.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
-- 0629: Bot API admission refuses a bot that is neither active nor in acceptance, and the seed
-- rows start in provisioning, so this fixture activates them explicitly.
update atum_private.app_bots set state='active'
  where app_id in ('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000003');
\set app '00000000-0000-4000-8000-000000000002'
\set app2 '00000000-0000-4000-8000-000000000003'
\set ver '41000000-0000-4000-8000-000000000010'
-- P1 recorded; P2 unrecorded (mapping appears later); P3 unrecorded with a stale pre-0411 attempt; P4 recorded, other-app/receipt cases.
insert into atum.principals(id,kind,state) values
 ('41000000-0000-4000-8000-000000000001','human','active'),('41000000-0000-4000-8000-000000000002','human','active'),
 ('41000000-0000-4000-8000-000000000003','human','active'),('41000000-0000-4000-8000-000000000004','human','active');
insert into atum.principal_identities(issuer,subject,principal) values
 ('https://mas.test','CHATID1','41000000-0000-4000-8000-000000000001'),('https://mas.test','CHATID2','41000000-0000-4000-8000-000000000002'),
 ('https://mas.test','CHATID3','41000000-0000-4000-8000-000000000003'),('https://mas.test','CHATID4','41000000-0000-4000-8000-000000000004');
insert into atum_private.human_matrix_users(principal,issuer,mas_user,matrix_user) values
 ('41000000-0000-4000-8000-000000000001','https://mas.test','CHATID1','@chatid1:atumplatform.com'),
 ('41000000-0000-4000-8000-000000000004','https://mas.test','CHATID4','@chatid4:atumplatform.com');
insert into atum.app_versions(id,app_id,version,runtime_kind,protocol_version,config_digest,status,conformance_status,
 conformance_evidence_digest,conformance_checked_at,approved_at)
 values(:'ver','00000000-0000-4000-8000-000000000002','411.synthetic','internal',2,repeat('1',64),'approved','passed',repeat('2',64),clock_timestamp(),clock_timestamp());
update atum.apps set status='active',active_version_id=:'ver',launch_policy='linked_only' where id=:'app';
select atum.bot_api_app_register(:'app');
select atum.bot_api_operator_set_mode(:'app','bot_api','chat identity test');
select atum.configure_app_launch_eligibility(:'app',true,'chat identity synthetic proof',false);
select atum.set_app_launch_endpoint_enabled(atum.register_bot_panel_launch(:'app',:'ver','/atum/launch/panel',array['library'],'https://app.example',true),true);
select atum.register_app_launch_signing_key('chat-key',rtrim(translate(encode(decode(repeat('a4',32),'hex'),'base64'),'+/','-_'),'='));
select atum.bot_api_token_put(:'app','CHATID123456',repeat('d',64));
select atum.bot_api_app_register(:'app2');
-- 0630: a v2 panel needs the person's current consent to a catalog-listed bot (bound Matrix identity).
update atum_private.app_bots set issuer='https://mas.test',mas_user='MOONBOT0411',matrix_user='@app-moon:atumplatform.com'
  where app_id='00000000-0000-4000-8000-000000000002';
select atum.app_bot_consent('41000000-0000-4000-8000-000000000001','moon',
 (select disclosure_version from atum_private.app_bots where slug='moon'),'en','ios');
create temporary table fixture(k text primary key,v jsonb);
create function pg_temp.chat(p_ref text,p_room text) returns bigint language sql as $$
 select (atum.bot_api_ingress_admit('00000000-0000-4000-8000-000000000002','client_sync',p_room,'ev-'||p_room,'message',p_room,
  jsonb_build_object('sender_principal_ref',p_ref,'timestamp',1793750400,'kind','text','text','hello'))->'update'->'message'->'from'->>'id')::bigint $$;
create function pg_temp.status(p uuid) returns jsonb language sql as $$ select atum.matrix_bot_panel_status(p,'00000000-0000-4000-8000-000000000002') $$;
create function pg_temp.issue(p uuid,n integer) returns jsonb language sql as $$
 select atum.matrix_issue_app_launch_code_for_version(p,'00000000-0000-4000-8000-000000000002','41000000-0000-4000-8000-000000000010','library',0,lpad(n::text,64,'0'),'https://atum.example','https://app.example') $$;
create function pg_temp.attempt_uid(j jsonb) returns bigint language sql as $$ select user_id from atum_private.bot_panel_attempts where id=(j->>'attempt_id')::uuid $$;

-- F1: reference = exactly the recorded Matrix ID, no fallback.
select is(atum_private.bot_api_person_ref('41000000-0000-4000-8000-000000000001'),'@chatid1:atumplatform.com','person ref is the recorded Matrix user ID');
select is(atum_private.bot_api_person_ref('41000000-0000-4000-8000-000000000002'),null::text,'no Matrix record: no reference (no principal-ID fallback)');
select ok(not has_function_privilege('service_role','atum_private.bot_api_person_ref(uuid)','execute'),'person ref is not callable by clients');
select ok(not has_function_privilege('service_role','atum_private.bot_panel_retire_stale_attempts(uuid,uuid)','execute'),'retire is not callable by clients');

-- Recorded human: chat id = panel attempt = launch subject = signed payload; chat-side link finds the attempt.
insert into fixture values('chat1',to_jsonb(pg_temp.chat('@chatid1:atumplatform.com','r1')));
insert into fixture values('status1',pg_temp.status('41000000-0000-4000-8000-000000000001'));
insert into fixture values('launch1',pg_temp.issue('41000000-0000-4000-8000-000000000001',1));
select is(pg_temp.attempt_uid((select v from fixture where k='status1')),(select v::bigint from fixture where k='chat1'),'recorded human: panel attempt carries the chat user id');
select is((select (bot_subject->>'user_id')::bigint from atum.app_launch_codes where id=(select (v->>'launch_id')::uuid from fixture where k='launch1')),
 (select v::bigint from fixture where k='chat1'),'recorded human: launch subject is the chat user id');
select is((select payload_utf8::jsonb->'subject'->>'user_id' from atum.app_launch_codes where id=(select (v->>'launch_id')::uuid from fixture where k='launch1')),
 (select v::text from fixture where k='chat1'),'recorded human: signed payload names the chat user id');
select isnt(atum.bot_panel_link_attempt('CHATID123456',repeat('d',64),(select v::bigint from fixture where k='chat1')),null::jsonb,'a chat-side link finds the panel attempt');

-- F1: unrecorded human is refused clearly and no second identity is allocated or stored.
select throws_ok($$select pg_temp.status('41000000-0000-4000-8000-000000000002')$$,'55000','bot_api_person_unrecorded','unrecorded human: status refused as retryable unrecorded (not an unlinked claim)');
select throws_ok($$select pg_temp.issue('41000000-0000-4000-8000-000000000002',2)$$,'55000','bot_api_person_unrecorded','unrecorded human: launch refused as retryable unrecorded (not an unlinked claim)');
select is((select count(*) from atum_private.bot_api_pairwise_ids where principal_ref='41000000-0000-4000-8000-000000000002')::int,0,'unrecorded human: no principal-ID identity was allocated');
select is((select count(*) from atum_private.bot_panel_attempts where principal='41000000-0000-4000-8000-000000000002')::int,0,'unrecorded human: no attempt stored');
-- F1: the mapping appears later; panel and chat agree from then on.
insert into atum_private.human_matrix_users(principal,issuer,mas_user,matrix_user)
 values('41000000-0000-4000-8000-000000000002','https://mas.test','CHATID2','@chatid2:atumplatform.com');
insert into fixture values('chat2',to_jsonb(pg_temp.chat('@chatid2:atumplatform.com','r2')));
insert into fixture values('status2',pg_temp.status('41000000-0000-4000-8000-000000000002'));
select is(pg_temp.attempt_uid((select v from fixture where k='status2')),(select v::bigint from fixture where k='chat2'),'mapping appeared later: attempt carries the chat user id');

-- F2: a pending attempt opened under another id (delayed mapping, rollback) is never reused and is retired.
insert into atum_private.bot_panel_bindings(app_id,principal) values(:'app','41000000-0000-4000-8000-000000000003');
insert into atum_private.bot_panel_attempts(id,app_id,principal,app_version_id,user_id,revision)
 values('41000000-0000-4000-8000-0000000000a3',:'app','41000000-0000-4000-8000-000000000003',:'ver',
  atum.bot_api_pairwise_id(:'app','person','41000000-0000-4000-8000-000000000003'),0);   -- the pre-0411 (principal-ID) id
insert into atum_private.human_matrix_users(principal,issuer,mas_user,matrix_user)
 values('41000000-0000-4000-8000-000000000003','https://mas.test','CHATID3','@chatid3:atumplatform.com');
insert into fixture values('chat3',to_jsonb(pg_temp.chat('@chatid3:atumplatform.com','r3')));
insert into fixture values('status3',pg_temp.status('41000000-0000-4000-8000-000000000003'));
select isnt((select v->>'attempt_id' from fixture where k='status3'),'41000000-0000-4000-8000-0000000000a3','id changed: the old attempt is not reused');
select is(pg_temp.attempt_uid((select v from fixture where k='status3')),(select v::bigint from fixture where k='chat3'),'id changed: the new attempt carries the chat user id');
select ok((select expires_at<=clock_timestamp() from atum_private.bot_panel_attempts where id='41000000-0000-4000-8000-0000000000a3'),'id changed: the old attempt is retired');
select is((select v->>'attempt_id' from fixture where k='status3'),pg_temp.status('41000000-0000-4000-8000-000000000003')->>'attempt_id','same id: the pending attempt is reused');

-- F3: the migration's retire (no arguments) touches only attempts whose stored id differs from the current reference's id.
insert into atum_private.bot_panel_bindings(app_id,principal) values(:'app2','41000000-0000-4000-8000-000000000001'),(:'app','41000000-0000-4000-8000-000000000004'),(:'app2','41000000-0000-4000-8000-000000000004');
insert into atum_private.bot_panel_attempts(id,app_id,principal,app_version_id,user_id,revision,receipt) values
 ('41000000-0000-4000-8000-0000000000b1',:'app',  '41000000-0000-4000-8000-000000000004',:'ver',111,0,null),   -- changed id: must retire
 ('41000000-0000-4000-8000-0000000000b2',:'app2', '41000000-0000-4000-8000-000000000004',:'ver',222,0,null),   -- changed id, other app: also stale for its own ref
 ('41000000-0000-4000-8000-0000000000b3',:'app',  '41000000-0000-4000-8000-000000000004',:'ver',333,0,'{"state":"linked"}'::jsonb); -- receipted: never touched
-- app2 case that must stay: the id already is the ref's id
insert into atum_private.bot_panel_attempts(id,app_id,principal,app_version_id,user_id,revision)
 values('41000000-0000-4000-8000-0000000000b4',:'app2','41000000-0000-4000-8000-000000000001',:'ver',
  atum.bot_api_pairwise_id(:'app2','person','@chatid1:atumplatform.com'),0);
-- an unreferenced person's attempt (no mapping at all): untouched
insert into atum_private.bot_panel_bindings(app_id,principal) values(:'app','41000000-0000-4000-8000-000000000002') on conflict do nothing;
insert into atum.principals(id,kind,state) values('41000000-0000-4000-8000-000000000005','human','active');
insert into atum_private.bot_panel_bindings(app_id,principal) values(:'app','41000000-0000-4000-8000-000000000005');
insert into atum_private.bot_panel_attempts(id,app_id,principal,app_version_id,user_id,revision)
 values('41000000-0000-4000-8000-0000000000b5',:'app','41000000-0000-4000-8000-000000000005',:'ver',555,0);
create temporary table before_state as
 select (select md5(string_agg(to_jsonb(c)::text,'' order by id)) from atum.app_launch_codes c) codes,
        (select md5(string_agg(to_jsonb(b)::text,'' order by app_id,principal)) from atum_private.bot_panel_bindings b) bindings;
select ok(atum_private.bot_panel_retire_stale_attempts()>=2,'migration retire: retired the changed-id attempts');
select ok((select expires_at<=clock_timestamp() from atum_private.bot_panel_attempts where id='41000000-0000-4000-8000-0000000000b1'),'migration retire: changed-id attempt (same app) retired');
select ok((select expires_at<=clock_timestamp() from atum_private.bot_panel_attempts where id='41000000-0000-4000-8000-0000000000b2'),'migration retire: changed-id attempt (other app) retired');
select ok((select expires_at>clock_timestamp() from atum_private.bot_panel_attempts where id='41000000-0000-4000-8000-0000000000b3'),'migration retire: a receipted attempt is untouched');
select ok((select expires_at>clock_timestamp() from atum_private.bot_panel_attempts where id='41000000-0000-4000-8000-0000000000b4'),'migration retire: another app''s already-correct attempt is untouched');
select ok((select expires_at>clock_timestamp() from atum_private.bot_panel_attempts where id='41000000-0000-4000-8000-0000000000b5'),'migration retire: a person with no reference is untouched');
select ok((select expires_at>clock_timestamp() from atum_private.bot_panel_attempts where id=(select (v->>'attempt_id')::uuid from fixture where k='status1')),'migration retire: the correct pending attempt is untouched');
select is(atum_private.bot_panel_retire_stale_attempts(),0,'migration retire is idempotent');
select is((select md5(string_agg(to_jsonb(c)::text,'' order by id)) from atum.app_launch_codes c),(select codes from before_state),'migration retire: launch codes unchanged');
select is((select md5(string_agg(to_jsonb(b)::text,'' order by app_id,principal)) from atum_private.bot_panel_bindings b),(select bindings from before_state),'migration retire: bindings unchanged');

-- A redeemed launch keeps its frozen wire through a retire.
select atum.store_app_launch_signature(id,signing_key_id,payload_utf8,repeat('A',86)) from atum.app_launch_codes where bot_subject is not null and code_hash=lpad('1',64,'0');
select is(atum.bot_panel_redeem('CHATID123456',repeat('d',64),lpad('1',64,'0'),'41000000-0000-4000-8000-000000000031',lpad('1',64,'0'),:'ver','https://app.example')->>'outcome','redeemed','launch redeemed');
select atum_private.bot_panel_retire_stale_attempts();
select is(atum.bot_panel_redeem('CHATID123456',repeat('d',64),lpad('1',64,'0'),'41000000-0000-4000-8000-000000000031',lpad('1',64,'0'),:'ver','https://app.example')->>'replay','true','redeemed launch replay survives the retire');
select * from finish();
rollback;
