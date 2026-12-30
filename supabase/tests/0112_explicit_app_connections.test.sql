begin;
create extension if not exists pgtap with schema extensions;
select no_plan();

select ok(has_function_privilege('service_role', 'atum.app_connection_state(uuid,uuid)', 'execute'),
  'the authenticated service boundary can read readiness');
select ok(not has_function_privilege('authenticated', 'atum.app_connection_state(uuid,uuid)', 'execute'),
  'clients cannot read provider identity authority directly');
insert into atum.apps(id,slug,display_name,verification_tier)
values ('a1030000-0000-4000-8000-000000000010','connection-probe','Connection probe','unverified');
select is((select connection_required from atum.apps where slug='connection-probe'),false,'registration defaults to protected compatibility until certified cutover');
insert into atum.app_versions(id,app_id,version,runtime_kind,protocol_version,config_digest,status,conformance_status,conformance_evidence_digest)
values ('a1030000-0000-4000-8000-000000000011','a1030000-0000-4000-8000-000000000010','1.0.0','internal',2,repeat('1',64),'approved','passed',repeat('2',64));
update atum.apps set active_version_id='a1030000-0000-4000-8000-000000000011',status='active',launch_policy='linked_only',connection_required=true
where id='a1030000-0000-4000-8000-000000000010';
insert into atum.app_claim_return_uris(app_id,app_version_id,return_uri)
values ('a1030000-0000-4000-8000-000000000010','a1030000-0000-4000-8000-000000000011','https://moon.example/linked');
insert into auth.users(id,instance_id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data,created_at,updated_at)
values ('a1030000-0000-4000-8000-000000000001','00000000-0000-0000-0000-000000000000','authenticated','authenticated','connections@example.test','',now(),'{}','{}',now(),now());
select * from atum.ensure_account_membership('a1030000-0000-4000-8000-000000000001',decode(repeat('13',32),'hex'),null,1);
create function pg_temp.connection() returns jsonb language sql as $$
  select atum.app_connection_state('a1030000-0000-4000-8000-000000000001','a1030000-0000-4000-8000-000000000010');
$$;
select is(pg_temp.connection(),jsonb_build_object('state','never_linked','connection_required',true,'available',false,'readiness','not_linked'),
  'an active catalog entry does not fabricate rollout eligibility or a link');
select atum.configure_app_launch_eligibility('a1030000-0000-4000-8000-000000000010',true,'connection test',true);
select is(pg_temp.connection()->>'available','false','an eligible app still requires cohort membership');
select atum.set_app_launch_cohort_member('a1030000-0000-4000-8000-000000000010','a1030000-0000-4000-8000-000000000001',true,'connection test');
select is(pg_temp.connection()->>'available','true','the existing cohort admits its member');
select is((select count(*) from atum.app_installations where app_id='a1030000-0000-4000-8000-000000000010'),0::bigint,
  'reading catalog readiness creates no installation');
select set_config('test.connection_initiation',(atum.issue_app_link_initiation_v2(
'a1030000-0000-4000-8000-000000000001','a1030000-0000-4000-8000-000000000010','desktop',repeat('7',64),repeat('8',64),120,1800))->>'initiation_id',true);
select atum.bind_app_link_initiation_v2(repeat('7',64),repeat('8',64));
select atum.member_disconnect_app_account('a1030000-0000-4000-8000-000000000001','a1030000-0000-4000-8000-000000000010');
select is((select state from atum.app_link_initiations where id=current_setting('test.connection_initiation')::uuid),'cancelled',
'Disconnect cancels a bound attempt even before the first installation exists');
select is((select count(*) from atum.app_installations where app_id='a1030000-0000-4000-8000-000000000010'),0::bigint,
'cancelling an initiation does not create a synthetic identity');
insert into atum.conversations(id,user_id,specialist,kind)
values ('a1030000-0000-4000-8000-000000000020','a1030000-0000-4000-8000-000000000001','connection-probe','specialist');
insert into atum.conversation_participants(conversation_id,participant_type,user_id,specialist,display_name)
values ('a1030000-0000-4000-8000-000000000020','user','a1030000-0000-4000-8000-000000000001',null,'Owner'),
('a1030000-0000-4000-8000-000000000020','specialist',null,'connection-probe','Connection probe');
select throws_ok($$insert into atum.messages(id,conversation_id,sender_type,sender_id,content)
values ('a1030000-0000-4000-8000-000000000021','a1030000-0000-4000-8000-000000000020','user','a1030000-0000-4000-8000-000000000001','Before Connect')$$,
'42501','app_connection_required','old clients cannot enqueue provider work before Connect');
select set_config('test.connection_claim',(atum.create_app_claim(
  'a1030000-0000-4000-8000-000000000010','a1030000-0000-4000-8000-000000000011',repeat('M',43),'connection-create-0001',600,
  'https://moon.example/linked',repeat('1',64),repeat('2',64)))->>'claim_id',true);
select atum.redeem_app_claim(current_setting('test.connection_claim')::uuid,'a1030000-0000-4000-8000-000000000001','connection-redeem-0001',repeat('3',64));
select set_config('test.connection_installation',pg_temp.connection()->>'installation_id',true);
update atum.apps set room_context_profile='atum.turn-room/1',advisory_context_profile='atum.turn-advisory/1' where slug='connection-probe';
select is(atum.group_specialist_availability('a1030000-0000-4000-8000-000000000001','connection-probe'),'specialist_not_linked','group use waits for provider acknowledgement');
select is(atum.private_advisory_specialist_availability('a1030000-0000-4000-8000-000000000001','connection-probe'),'unavailable','private advisory use waits for provider acknowledgement');
select is(pg_temp.connection()->>'state','linked','explicit claim establishes the existing account link');
select is(pg_temp.connection()->>'readiness','pending','claim settlement alone does not prove the provider applied it');
update atum.app_claim_lifecycle_outbox set delivered_at=clock_timestamp()
where claim_id=current_setting('test.connection_claim')::uuid;
select is(pg_temp.connection()->>'readiness','ready','the matching epoch acknowledgement makes the link ready');
-- A real launch flows through issuance, signing, redemption and the existing ledger.
select atum.set_app_launch_endpoint_enabled(atum.register_app_launch_endpoint(
  'a1030000-0000-4000-8000-000000000010','a1030000-0000-4000-8000-000000000011','/atum/launch',array['chat'],
  atum.app_launch_declaration_digest('a1030000-0000-4000-8000-000000000010','a1030000-0000-4000-8000-000000000011','/atum/launch',array['chat'])),true);
select atum.register_app_launch_signing_key('connection-launch-key',rtrim(translate(encode(decode(repeat('a3',32),'hex'),'base64'),'+/','-_'),'='));
select set_config('test.connection_launch',(atum.issue_app_launch_code(
  'a1030000-0000-4000-8000-000000000001','a1030000-0000-4000-8000-000000000010','chat',1,repeat('e',64),
  'https://atum.example','https://moon.example'))->>'launch_id',true);
create function pg_temp.launch_authorized() returns boolean language sql as $$
  select atum.app_launch_session_authorized('a1030000-0000-4000-8000-000000000010',current_setting('test.connection_launch')::uuid);
$$;
select is(pg_temp.launch_authorized(),false,'a prepared launch is not a browser session');
select atum.store_app_launch_signature(current_setting('test.connection_launch')::uuid,'connection-launch-key',
  (select payload_utf8 from atum.app_launch_codes where id=current_setting('test.connection_launch')::uuid),
  rtrim(translate(encode(decode(repeat('a4',64),'hex'),'base64'),E'+/\n','-_'),'='));
select atum.redeem_app_launch_code('a1030000-0000-4000-8000-000000000010',repeat('e',64),'a1030000-0000-4000-8000-000000000042',repeat('f',64));
select is(pg_temp.launch_authorized(),true,'a redeemed launch uses current ready connection authority');
select is(atum.app_launch_session_authorized('00000000-0000-4000-8000-000000000003',current_setting('test.connection_launch')::uuid),false,
  'another provider cannot validate this launch');
-- Exercise the real private advisory admission, frozen retry and reply paths.
insert into atum_private.private_advisory_runtime_settings(singleton,enabled) values(true,true)
  on conflict(singleton) do update set enabled=true;
insert into atum.handles(user_id,handle,display_name) values('a1030000-0000-4000-8000-000000000001','connection-owner','Connection Owner');
select is(atum.group_specialist_availability('a1030000-0000-4000-8000-000000000001','connection-probe'),'available','ready connection uses the existing group membership contract');
-- Two humans share one app membership, but keep separate connection authority.
insert into auth.users(id,email,email_confirmed_at,created_at,updated_at) values('a1030000-0000-4000-8000-000000000002','connection-peer@example.test',now(),now(),now());
select * from atum.ensure_account_membership('a1030000-0000-4000-8000-000000000002',decode(repeat('14',32),'hex'),null,1);
insert into atum.handles(user_id,handle,display_name) values('a1030000-0000-4000-8000-000000000002','connection-peer','Connection Peer');
insert into atum.contacts(owner_user_id,contact_user_id) values('a1030000-0000-4000-8000-000000000001','a1030000-0000-4000-8000-000000000002');
insert into atum_private.group_runtime_settings(singleton,creation_enabled,addressing_enabled) values(true,true,true)
  on conflict(singleton) do update set creation_enabled=true,addressing_enabled=true;
select atum.set_app_launch_cohort_member('a1030000-0000-4000-8000-000000000010','a1030000-0000-4000-8000-000000000002',true,'connection peer test');
select set_config('test.connection_peer_claim',(atum.create_app_claim(
  'a1030000-0000-4000-8000-000000000010','a1030000-0000-4000-8000-000000000011',repeat('N',43),'connection-peer-create',600,
  'https://moon.example/linked',repeat('9',64),repeat('a',64)))->>'claim_id',true);
select atum.redeem_app_claim(current_setting('test.connection_peer_claim')::uuid,'a1030000-0000-4000-8000-000000000002','connection-peer-redeem',repeat('b',64));
update atum.app_claim_lifecycle_outbox set delivered_at=clock_timestamp() where claim_id=current_setting('test.connection_peer_claim')::uuid;
create temporary table connection_group as select atum.create_group_conversation('a1030000-0000-4000-8000-000000000001','Connection group',array['a1030000-0000-4000-8000-000000000002'::uuid],gen_random_uuid()) result;
select atum.add_group_specialist('a1030000-0000-4000-8000-000000000001',(select(result->>'conversation_id')::uuid from connection_group),'connection-probe',gen_random_uuid());
select atum.desktop_enqueue_room_addressed_message(actor,(select(result->>'conversation_id')::uuid from connection_group),source,'@Connection probe','en',
  '{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"specialist","id":"connection-probe"},"revision":1,"start_offset":0,"end_offset":17}]}',null,null)
from (values('a1030000-0000-4000-8000-000000000001'::uuid,'a1030000-0000-4000-8000-000000000050'::uuid),('a1030000-0000-4000-8000-000000000002'::uuid,'a1030000-0000-4000-8000-000000000051'::uuid)) pair(actor,source);
select is((select count(distinct invocation_installation_id) from atum.addressed_turn_jobs where source_message_id in ('a1030000-0000-4000-8000-000000000050','a1030000-0000-4000-8000-000000000051')),2::bigint,'two room invokers retain two owned app connections');
select is((select invocation_installation_id::text from atum.addressed_turn_jobs where source_message_id='a1030000-0000-4000-8000-000000000050'),current_setting('test.connection_installation'),'owner room turn pins the existing flat identity');
select is((select count(*) from atum.conversation_participants where conversation_id=(select(result->>'conversation_id')::uuid from connection_group) and participant_type='specialist'),1::bigint,'the room keeps one app membership without a duplicate identity layer');
create temporary table connection_advisory as select atum.create_private_advisory_conversation(
  'a1030000-0000-4000-8000-000000000001','Connection advisory',
  jsonb_build_array(jsonb_build_object('target',jsonb_build_object('type','specialist','id','connection-probe'))),gen_random_uuid()) result;
select atum.desktop_send_private_advisory_message('a1030000-0000-4000-8000-000000000001',
  (select (result->>'conversation_id')::uuid from connection_advisory),
  'a1030000-0000-4000-8000-000000000030','Private question','en',null,repeat('d',64),null);
create temporary table connection_advisory_job as select * from atum.claim_private_advisory_specialist_jobs(1,150,
  'a1030000-0000-4000-8000-000000000001',(select (result->>'conversation_id')::uuid from connection_advisory));
select is((select invocation_installation_id::text from connection_advisory_job),current_setting('test.connection_installation'),'advisory admission retains the same flat app identity');
select is((select invocation_link_epoch from connection_advisory_job),1,'advisory admission pins the accepted epoch');
select ok((select atum.preflight_private_advisory_turn_job(id,lease_token) from connection_advisory_job) is not null,'current connection permits real advisory context');
select atum.freeze_private_advisory_turn_request(id,lease_token,'{"frozen":true}',repeat('f',64)) from connection_advisory_job;
create function pg_temp.persist_advisory() returns jsonb language sql as $$
  select atum.persist_private_advisory_turn_reply(id,lease_token,'a1030000-0000-4000-8000-000000000031','Late advisory reply') from connection_advisory_job;
$$;
insert into atum.messages(id,conversation_id,sender_type,sender_id,content)
values ('a1030000-0000-4000-8000-000000000022','a1030000-0000-4000-8000-000000000020','user','a1030000-0000-4000-8000-000000000001','After Connect');
create function pg_temp.persist_turn() returns jsonb language sql as $$
select atum.persist_specialist_turn_reply(id,lease_token,'a1030000-0000-4000-8000-000000000023','A late private reply')
from atum.specialist_turn_jobs where source_message_id='a1030000-0000-4000-8000-000000000022';
$$;
select is((select identity_installation_id::text from atum.specialist_turn_jobs where source_message_id='a1030000-0000-4000-8000-000000000022'),
current_setting('test.connection_installation'),'enqueue pins the existing My Moon installation');
select is((select identity_link_epoch from atum.specialist_turn_jobs where source_message_id='a1030000-0000-4000-8000-000000000022'),1,'enqueue pins the accepted link epoch');
select * from atum.claim_specialist_turn_job('a1030000-0000-4000-8000-000000000022','connection-probe');
create function pg_temp.prepare_turn() returns jsonb language sql as $$
select atum.prepare_app_connection_turn(id,lease_token) from atum.specialist_turn_jobs where source_message_id='a1030000-0000-4000-8000-000000000022';
$$;
select is(pg_temp.prepare_turn()->>'state','linked','execution authorizes the same accepted connection');
select atum.member_disconnect_app_account('a1030000-0000-4000-8000-000000000001','a1030000-0000-4000-8000-000000000010');
select is((select status from atum.addressed_turn_jobs where source_message_id='a1030000-0000-4000-8000-000000000050'),'dead_lettered','disconnect terminates only the withdrawing invoker room work');
select is((select status from atum.addressed_turn_jobs where source_message_id='a1030000-0000-4000-8000-000000000051'),'pending','another member retains their own connected app work');
select is((select count(*) from atum.conversation_participants where conversation_id=(select(result->>'conversation_id')::uuid from connection_group) and participant_type='specialist' and left_at is null),1::bigint,'disconnect preserves room app membership and history');
select is(pg_temp.connection()->>'cleanup','pending','withdrawn authority does not claim provider session cleanup finished');
update atum.app_claim_lifecycle_outbox set delivered_at=clock_timestamp() where app_id='a1030000-0000-4000-8000-000000000010' and event_type='link.unlinked';
select is(pg_temp.connection()->>'cleanup','complete','only acknowledged unlink delivery confirms provider cleanup');
select is(pg_temp.launch_authorized(),false,'Disconnect immediately withdraws launch session authority before provider lifecycle delivery');
select is(pg_temp.prepare_turn()->>'reason','app_connection_changed','disconnect terminates accepted work before dispatch');
select is(pg_temp.connection()->>'state','unlinked','disconnect withdraws link authority');
select is(pg_temp.connection()->>'readiness','not_linked','a delivered old claim cannot make a withdrawn link ready');
select set_config('test.connection_claim2',(atum.create_app_claim(
  'a1030000-0000-4000-8000-000000000010','a1030000-0000-4000-8000-000000000011',repeat('M',43),'connection-create-0002',600,
  'https://moon.example/linked',repeat('4',64),repeat('5',64)))->>'claim_id',true);
select atum.redeem_app_claim(current_setting('test.connection_claim2')::uuid,'a1030000-0000-4000-8000-000000000001','connection-redeem-0002',repeat('6',64));
select throws_ok('select pg_temp.persist_advisory()','55000','private_advisory_delivery_unavailable','the real advisory finalizer rejects an old epoch after reconnect');
select is((select count(*) from atum.messages where id='a1030000-0000-4000-8000-000000000031'),0::bigint,'withdrawal prevents a late advisory reply from entering history');
select ok((select atum.preflight_private_advisory_turn_job(id,lease_token) from connection_advisory_job) is null,'a frozen advisory retry cannot bypass reconnect authority');
select is((select last_error_code from atum.private_advisory_turn_jobs where id=(select id from connection_advisory_job)),'link_changed','stale advisory work is cancelled with its existing reason');
select is(pg_temp.launch_authorized(),false,'reconnect cannot revive a session created for the old epoch');
select is(pg_temp.prepare_turn()->>'reason','app_connection_changed','reconnect cannot retry an old turn as the new account binding');
select throws_ok('select pg_temp.persist_turn()','42501','app_connection_changed','the real reply finalizer refuses a disconnected/relinked epoch');
select is((select count(*) from atum.messages where id='a1030000-0000-4000-8000-000000000023'),0::bigint,'the rejected finalizer rolls back the late reply');
select throws_ok($$update atum.specialist_turn_jobs set status='completed',lease_token=null,lease_expires_at=null
where source_message_id='a1030000-0000-4000-8000-000000000022'$$,
'42501','app_connection_changed','the final commit fence rejects a stale epoch');
select throws_ok($$update atum.specialist_turn_jobs set identity_link_epoch=3
where source_message_id='a1030000-0000-4000-8000-000000000022'$$,
'22023','invocation_identity_is_immutable','accepted work cannot be rebound to a new epoch');
select is(pg_temp.connection()->>'installation_id',current_setting('test.connection_installation'),'reconnect preserves My Moon identity');
select is(pg_temp.connection()->>'readiness','pending','a previous epoch acknowledgement cannot satisfy reconnect');
update atum.app_claim_lifecycle_outbox set dead_lettered_at=clock_timestamp()
where claim_id=current_setting('test.connection_claim2')::uuid;
select is(pg_temp.connection()->>'readiness','unavailable','failed lifecycle delivery stays distinct from browser progress');
select atum.set_app_launch_cohort_member('a1030000-0000-4000-8000-000000000010','a1030000-0000-4000-8000-000000000001',false,'connection test removal');
select is(pg_temp.connection()->>'available','false','withdrawn cohort eligibility takes effect without destroying history');
select is(pg_temp.connection()->>'state','linked','availability and connection remain separate authorities');
-- The upstream shared-discussion contract remains usable with explicit links.
select atum.set_app_launch_cohort_member('a1030000-0000-4000-8000-000000000010','a1030000-0000-4000-8000-000000000001',true,'shared connection test');
update atum.app_claim_lifecycle_outbox set dead_lettered_at=null,delivered_at=clock_timestamp() where claim_id=current_setting('test.connection_claim2')::uuid;
update atum.apps set room_context_profile='atum.turn-room/2' where slug='connection-probe';
update atum_private.group_runtime_settings set shared_agents_enabled=true;
select is(atum.group_specialist_availability('a1030000-0000-4000-8000-000000000001','connection-probe'),'available','explicit readiness preserves the upstream shared app protocol');
create temporary table connected_shared_group as select atum.create_shared_group('a1030000-0000-4000-8000-000000000001','Connected shared group',array['a1030000-0000-4000-8000-000000000002'::uuid],array['connection-probe'],array[]::uuid[],gen_random_uuid()) result;
insert into atum.messages(id,conversation_id,sender_type,sender_id,content) values('a1030000-0000-4000-8000-000000000054',(select(result->>'conversation_id')::uuid from connected_shared_group),'user','a1030000-0000-4000-8000-000000000002','Peer shared-room context');
select atum.desktop_enqueue_shared_group_message('a1030000-0000-4000-8000-000000000001',(select(result->>'conversation_id')::uuid from connected_shared_group),'a1030000-0000-4000-8000-000000000055','@Connection probe','en',
  '{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"specialist","id":"connection-probe"},"revision":1,"start_offset":0,"end_offset":17}]}',null,null);
create temporary table connected_shared_job as select * from atum.claim_addressed_room_jobs(1,150);
select is((select context_policy from connected_shared_job),'shared_group','new shared rooms keep their actual context contract');
select is((select invocation_installation_id::text from connected_shared_job),current_setting('test.connection_installation'),'shared invocation keeps the same flat app identity');
create temporary table connected_shared_preflight as select atum.preflight_addressed_turn_job(id,lease_token) result from connected_shared_job;
select ok((select result::text like '%Peer shared-room context%' from connected_shared_preflight),'current explicit connection permits the existing shared-room history');
select is((select atum.persist_addressed_turn_reply(id,lease_token,'a1030000-0000-4000-8000-000000000056','Connected shared reply')->>'state' from connected_shared_job),'completed','actual shared-room finalizer remains usable');
select * from finish();
rollback;
