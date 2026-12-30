begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(60);

select is((select status from atum.apps where id='337ead93-5add-4977-b4c9-88a6cdc531bc'),
  'disabled','Skinexa candidate app is inert by default');
select is((select state from atum_private.app_bots where slug='skinexa'),
  'paused','Skinexa bot is paused by default');
select is((select direct_profile from atum_private.app_bots where slug='skinexa'),
  'atum.turn-memory/2','Skinexa explicitly selects the authority-bearing direct profile');
select ok((select guest_enabled and not groups_enabled and not retrieval_enabled
  from atum_private.app_bots where slug='skinexa'),
  'guest is explicit while groups and unproved canonical retrieval stay off');
select is((select count(*)::integer from atum.app_versions
  where app_id='337ead93-5add-4977-b4c9-88a6cdc531bc'),0,
  'candidate registration fabricates no approved provider version');
select is((select count(*)::integer from atum.app_launch_eligible_apps
  where app_id='337ead93-5add-4977-b4c9-88a6cdc531bc'),0,
  'candidate registration fabricates no launch eligibility');
select is((select avatar_sha256 from atum_private.app_bots where slug='skinexa'),
  'f2faeee5d710a8708c39933c1b65749ee902a07c12de994e2e7fbf84b32709f6',
  'catalog pins the logo sourced from Skinexa v1.19.0');
select ok(not has_function_privilege('service_role',
  'atum_private.app_bot_guest_authority_is_current(uuid,uuid,uuid,uuid,text,timestamp with time zone)','execute'),
  'service cannot call private G directly');
select ok(not has_function_privilege('service_role',
  'atum_private.app_bot_consent_accept(uuid,text,integer,text,text)','execute'),
  'service cannot bypass the public consent wrappers');
select ok(not has_table_privilege('service_role','atum_private.app_bot_turns','select,insert,update,delete'),
  'guest artifact columns do not widen direct ledger access');

select is(atum_private.app_bot_consent_microseconds('2026-10-20 03:04:05.123456+00'),
  '2026-10-20T03:04:05.123456Z','consent binding preserves all six PostgreSQL microseconds');
select is(atum_private.app_bot_uuid8(decode('000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f','hex'),
  'atum.app-bot.dm/1'||E'\n'||'00000000-0000-4000-8000-000000000002'||E'\n'||'11111111-1111-4111-8111-111111111111')::text,
  'e8b89362-5089-8825-bab2-fae827cbc662','Moon v1 conversation bytes are unchanged');
select is(atum_private.app_bot_uuid8(decode('000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f','hex'),
  'atum.app-bot.dm/1'||E'\n'||'00000000-0000-4000-8000-000000000003'||E'\n'||'11111111-1111-4111-8111-111111111111')::text,
  '326dafb0-dd59-8932-b7c8-943c97d69c78','Andy v1 conversation bytes are unchanged');
select is(atum_private.app_bot_v2_conversation_id(
  decode('000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f','hex'),'guest',
  '337ead93-5add-4977-b4c9-88a6cdc531bc','11111111-1111-4111-8111-111111111111',
  '22222222-2222-4222-8222-222222222222','2026-10-20 03:04:05.123456+00',null)::text,
  '8b9e181b-8923-8ff5-8fff-debaafdbda55','guest conversation binds installation and exact consent microseconds');
select is(atum_private.app_bot_v2_conversation_id(
  decode('000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f','hex'),'linked',
  '337ead93-5add-4977-b4c9-88a6cdc531bc','11111111-1111-4111-8111-111111111111',
  '22222222-2222-4222-8222-222222222222',null,7)::text,
  '84df3067-f096-8ab7-8dcb-70fa93af238b','linked v2 conversation binds installation and epoch');
select is(atum_private.app_bot_envelope_fingerprint_v2(
  '33333333-3333-4333-8333-333333333333','8b9e181b-8923-8ff5-8fff-debaafdbda55',
  'ps_SkinexaFixture_0123456789ABCDEFG','22222222-2222-4222-8222-222222222222',
  'guest',null,'vi','Người dùng Atum','44444444-4444-4444-8444-444444444444'),
  '01cd5690cdea1273d60e0f275214eb12247df739c698b6c74ec2a47a2f4a0c0a',
  'guest v2 metadata fingerprint matches the frozen cross-language vector');

insert into atum.principals(id,kind,state)
values('26600000-0000-4000-8000-000000000001','human','active');
insert into atum.principal_identities(issuer,subject,principal)
values('https://mas.test','SKINEXAOWNER','26600000-0000-4000-8000-000000000001');
select is(atum.matrix_human_user_record('26600000-0000-4000-8000-000000000001',
  'https://mas.test','SKINEXAOWNER','@skinexa_owner:atum.test')->>'replayed','false',
  'fixture records one authenticated human Matrix sender');

insert into atum.app_versions(
  id,app_id,version,runtime_kind,protocol_version,config_digest,status,conformance_status,
  conformance_evidence_digest,conformance_checked_at,approved_at
) values(
  '26600000-0000-4000-8000-000000000010','337ead93-5add-4977-b4c9-88a6cdc531bc',
  '266.synthetic','internal',2,repeat('1',64),'approved','passed',repeat('2',64),clock_timestamp(),clock_timestamp()
);
update atum.apps set status='active',active_version_id='26600000-0000-4000-8000-000000000010',
  launch_policy='linked_only',connection_required=true
where id='337ead93-5add-4977-b4c9-88a6cdc531bc';
select is(atum.configure_app_launch_eligibility('337ead93-5add-4977-b4c9-88a6cdc531bc',
  true,'0266 synthetic proof',false)->>'eligible','true',
  'synthetic proof enables launch only inside its rolled-back transaction');
select ok(atum.set_app_launch_endpoint_enabled(atum.register_app_launch_endpoint(
  '337ead93-5add-4977-b4c9-88a6cdc531bc','26600000-0000-4000-8000-000000000010',
  '/atum/launch',array['chat'],atum.app_launch_declaration_digest(
    '337ead93-5add-4977-b4c9-88a6cdc531bc','26600000-0000-4000-8000-000000000010',
    '/atum/launch',array['chat'])),true),'synthetic proof installs the exact chat launch declaration');
select ok(atum.register_app_launch_signing_key('skinexa-266-key',
  rtrim(translate(encode(decode(repeat('a3',32),'hex'),'base64'),'+/','-_'),'=')),
  'synthetic proof registers a local launch key');

select ok(atum.app_bot_provision('tap','skinexa','https://mas.test','SKINEXA_BOT'),
  'paused candidate can receive its fixed MAS identity without activation');
select is((select state from atum_private.app_bots where slug='skinexa'),'paused',
  'provisioning leaves the candidate paused');
select set_config('sk.host',gen_random_uuid()::text,true);
select set_config('sk.instance',gen_random_uuid()::text,true);
select ok(atum.app_bot_host_add('tap',current_setting('sk.host')::uuid,repeat('a',64)),
  'fixture adds an authenticated host');
select ok(atum.app_bot_lease(current_setting('sk.host')::uuid,repeat('a',64),'skinexa',
  current_setting('sk.instance')::uuid,'acquire') is not null,'fixture acquires the candidate lease');
select ok(atum.app_bot_device_publish(current_setting('sk.host')::uuid,repeat('a',64),'skinexa',
  current_setting('sk.instance')::uuid,1,'ATUM_APP_BOT_SKINEXA_1',repeat('A',43),repeat('B',43)) is not null,
  'fixture publishes the fixed candidate device');
select ok(atum.app_bot_set_state('tap','skinexa','active'),'fixture activation is explicit');
select ok((select (x->>'guest_enabled')::boolean and x->>'direct_profile'='atum.turn-memory/2'
  from jsonb_array_elements(atum.app_bot_catalog('26600000-0000-4000-8000-000000000001')) x
  where x->>'slug'='skinexa'),'catalog advertises the exact guest capability pair');
select is(atum.app_bot_status('26600000-0000-4000-8000-000000000001','skinexa')->'guest'->>'state',
  'start_required','listing does not create a guest installation');
select is((select count(*)::integer from atum.app_installations
  where app_id='337ead93-5add-4977-b4c9-88a6cdc531bc' and principal='26600000-0000-4000-8000-000000000001'),0,
  'status validation performed no identity write');

select is(atum.app_bot_consent('26600000-0000-4000-8000-000000000001','skinexa',1,'vi')
  ->'guest'->>'state','ready','deliberate Start prepares identity and establishes G');
select set_config('sk.installation',(select id::text from atum.app_installations
  where app_id='337ead93-5add-4977-b4c9-88a6cdc531bc' and principal='26600000-0000-4000-8000-000000000001'),true);
select set_config('sk.subject',(select s.subject_token from atum.app_installations i
  join atum.app_subjects s on s.id=i.subject_id where i.id=current_setting('sk.installation')::uuid),true);
select set_config('sk.consent',(select accepted_at::text from atum_private.app_bot_consents
  where app_id='337ead93-5add-4977-b4c9-88a6cdc531bc' and principal='26600000-0000-4000-8000-000000000001'),true);
select ok(atum_private.app_bot_guest_authority_is_current(
  '26600000-0000-4000-8000-000000000001','337ead93-5add-4977-b4c9-88a6cdc531bc',
  '26600000-0000-4000-8000-000000000010',current_setting('sk.installation')::uuid,
  current_setting('sk.subject'),current_setting('sk.consent')::timestamptz),'G accepts the current frozen generation');
select ok(atum.app_bot_consent('26600000-0000-4000-8000-000000000001','skinexa',1,'en') is not null,
  'same-version Resume is idempotent');
select is((select accepted_at::text from atum_private.app_bot_consents
  where app_id='337ead93-5add-4977-b4c9-88a6cdc531bc' and principal='26600000-0000-4000-8000-000000000001'),
  current_setting('sk.consent'),'same-version Resume preserves the exact consent timestamp');

create temporary table pg_temp.skinexa_results(label text primary key,result jsonb not null) on commit drop;
insert into pg_temp.skinexa_results values('first',atum.app_bot_turn_begin(
  current_setting('sk.host')::uuid,repeat('a',64),'skinexa',current_setting('sk.instance')::uuid,
  '!skinexa:atum.test','$first',clock_timestamp(),'@skinexa_owner:atum.test','D','direct','direct',5,
  null,null,repeat('c',64),decode('000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f','hex')));
select is((select result->'grant'->>'authority' from pg_temp.skinexa_results where label='first'),
  'guest','guest admission freezes the explicit authority');
select is((select result->'grant'->>'profile' from pg_temp.skinexa_results where label='first'),
  'atum.turn-memory/2','guest admission freezes v2 without modifying v1');
select is((select result->'grant'->>'guest_consent_at' from pg_temp.skinexa_results where label='first'),
  to_jsonb(current_setting('sk.consent')::timestamptz)#>>'{}','grant projects the frozen consent instant');
select is((atum.app_bot_turn_attempt_begin(current_setting('sk.host')::uuid,repeat('a',64),'skinexa',
  current_setting('sk.instance')::uuid,(select (result->>'turn_id')::uuid from pg_temp.skinexa_results where label='first'),
  'execution')->>'attempt')::integer,1,'current G admits the first provider execution attempt');
select ok(atum.app_bot_consent_revoke('26600000-0000-4000-8000-000000000001','skinexa'),
  'guest revoke closes the generation');
select is(atum.app_bot_turn_attempt_begin(current_setting('sk.host')::uuid,repeat('a',64),'skinexa',
  current_setting('sk.instance')::uuid,(select (result->>'turn_id')::uuid from pg_temp.skinexa_results where label='first'),
  'execution')->>'outcome','needs_setup','revocation refuses a new execution attempt before provider I/O');
select is((select count(*)::integer from atum_private.app_bot_turn_attempts where turn_id=(
  select (result->>'turn_id')::uuid from pg_temp.skinexa_results where label='first')),1,
  'revocation inserts no second execution attempt');

select ok(atum.app_bot_consent('26600000-0000-4000-8000-000000000001','skinexa',1,'vi') is not null,
  'explicit restart reconsents after revoke');
select set_config('sk.consent2',(select accepted_at::text from atum_private.app_bot_consents
  where app_id='337ead93-5add-4977-b4c9-88a6cdc531bc' and principal='26600000-0000-4000-8000-000000000001'),true);
select ok(current_setting('sk.consent2')::timestamptz>current_setting('sk.consent')::timestamptz,
  'reconsent strictly advances PostgreSQL microseconds');
select ok(not atum_private.app_bot_guest_authority_is_current(
  '26600000-0000-4000-8000-000000000001','337ead93-5add-4977-b4c9-88a6cdc531bc',
  '26600000-0000-4000-8000-000000000010',current_setting('sk.installation')::uuid,
  current_setting('sk.subject'),current_setting('sk.consent')::timestamptz),
  'old artifact generation is stale after reconsent');

insert into pg_temp.skinexa_results values('second',atum.app_bot_turn_begin(
  current_setting('sk.host')::uuid,repeat('a',64),'skinexa',current_setting('sk.instance')::uuid,
  '!skinexa:atum.test','$second',clock_timestamp(),'@skinexa_owner:atum.test','D','direct','direct',6,
  null,null,repeat('d',64),decode('000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f','hex')));
select isnt((select result->'grant'->>'conversation_id' from pg_temp.skinexa_results where label='second'),
  (select result->'grant'->>'conversation_id' from pg_temp.skinexa_results where label='first'),
  'fresh consent starts a distinct provider conversation');
select is((atum.app_bot_turn_attempt_begin(current_setting('sk.host')::uuid,repeat('a',64),'skinexa',
  current_setting('sk.instance')::uuid,(select (result->>'turn_id')::uuid from pg_temp.skinexa_results where label='second'),
  'execution')->>'attempt')::integer,1,'current generation admits the completed-reply execution');
select ok(atum.app_bot_turn_attempt_finish(current_setting('sk.host')::uuid,repeat('a',64),'skinexa',
  current_setting('sk.instance')::uuid,(select (result->>'turn_id')::uuid from pg_temp.skinexa_results where label='second'),
  'execution',1,'result','reply'),'completed-reply attempt settles normally');
select is(atum.app_bot_turn_finish(current_setting('sk.host')::uuid,repeat('a',64),'skinexa',
  current_setting('sk.instance')::uuid,(select (result->>'turn_id')::uuid from pg_temp.skinexa_results where label='second'),
  'reply',false,repeat('1',64),array[repeat('2',64)])->>'outcome','reply','completed reply becomes immutable evidence');
select ok(atum.app_bot_set_retrieval('tap','skinexa',true),'test enables retrieval only after its synthetic receipt proof');
insert into pg_temp.skinexa_results values('third',atum.app_bot_turn_begin(
  current_setting('sk.host')::uuid,repeat('a',64),'skinexa',current_setting('sk.instance')::uuid,
  '!skinexa:atum.test','$third',clock_timestamp(),'@skinexa_owner:atum.test','D','direct','direct',5,
  null,null,repeat('3',64),decode('000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f','hex')));

select set_config('sk.launch',(atum.matrix_issue_app_launch_code_for_version(
  '26600000-0000-4000-8000-000000000001','337ead93-5add-4977-b4c9-88a6cdc531bc',
  '26600000-0000-4000-8000-000000000010','chat',1,repeat('e',64),
  'https://api.atumplatform.com','https://skinexa.ai'))->>'launch_id',true);
select is((select atum_private.app_bot_consent_microseconds(guest_consent_at)
  from atum.app_launch_codes where id=current_setting('sk.launch')::uuid),
  atum_private.app_bot_consent_microseconds(current_setting('sk.consent2')::timestamptz),
  'guest launch freezes the exact current consent generation');
select ok(atum.store_app_launch_signature(current_setting('sk.launch')::uuid,'skinexa-266-key',
  (select payload_utf8 from atum.app_launch_codes where id=current_setting('sk.launch')::uuid),
  rtrim(translate(encode(decode(repeat('a4',64),'hex'),'base64'),E'+/\n','-_'),'=')),
  'synthetic signer stores the existing launch/1 signature');
select is(atum.redeem_app_launch_code('337ead93-5add-4977-b4c9-88a6cdc531bc',repeat('e',64),
  '26600000-0000-4000-8000-000000000020',repeat('f',64))->>'outcome','redeemed',
  'current G permits one guest launch redemption');
select ok(atum.app_launch_session_authorized('337ead93-5add-4977-b4c9-88a6cdc531bc',
  current_setting('sk.launch')::uuid),'redeemed guest launch is authorized while G remains current');

select is(atum.matrix_member_disconnect_app_account('26600000-0000-4000-8000-000000000001',
  '337ead93-5add-4977-b4c9-88a6cdc531bc')->>'state','never_linked',
  'disconnect keeps the stable never-linked installation without fabricating a link');
select is(atum.app_bot_status('26600000-0000-4000-8000-000000000001','skinexa')->'guest'->>'state',
  'start_required','disconnect revokes guest consent in the same transaction');
select ok(not atum.app_launch_session_authorized('337ead93-5add-4977-b4c9-88a6cdc531bc',
  current_setting('sk.launch')::uuid),'disconnect immediately withdraws browser session authority');
select is(atum.redeem_app_launch_code('337ead93-5add-4977-b4c9-88a6cdc531bc',repeat('e',64),
  '26600000-0000-4000-8000-000000000020',repeat('f',64))->>'outcome','invalid',
  'frozen redemption replay cannot revive revoked guest authority');
select is(atum.app_bot_turn_attempt_begin(current_setting('sk.host')::uuid,repeat('a',64),'skinexa',
  current_setting('sk.instance')::uuid,(select (result->>'turn_id')::uuid from pg_temp.skinexa_results where label='second'),
  'retrieval')->>'outcome','needs_setup','disconnect refuses completed-reply retrieval before provider I/O');
select is((select outcome_code from atum_private.app_bot_turns where id=(
  select (result->>'turn_id')::uuid from pg_temp.skinexa_results where label='second')),'reply',
  'retrieval refusal preserves immutable completed reply evidence');
select is(atum.app_bot_turn_attempt_begin(current_setting('sk.host')::uuid,repeat('a',64),'skinexa',
  current_setting('sk.instance')::uuid,(select (result->>'turn_id')::uuid from pg_temp.skinexa_results where label='third'),
  'execution')->>'outcome','needs_setup','disconnect refuses the next native execution attempt');
select is((select count(*)::integer from atum_private.app_bot_turn_attempts where turn_id=(
  select (result->>'turn_id')::uuid from pg_temp.skinexa_results where label='third')),0,
  'disconnect refusal inserts no provider attempt');

select * from finish();
rollback;
