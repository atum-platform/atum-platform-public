begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
-- 0629: Bot API admission refuses a bot that is neither active nor in acceptance, and the seed
-- rows start in provisioning, so this fixture activates them explicitly.
update atum_private.app_bots set state='active'
  where app_id in ('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000003');

select is(atum.bot_api_app_register('00000000-0000-4000-8000-000000000002')->>'mode','bot_api','Moon registration defaults to Bot API mode');
select is(atum.bot_api_app_register('00000000-0000-4000-8000-000000000003')->>'mode','bot_api','Andy registration independently defaults to Bot API mode');
select is(atum.bot_api_operator_set_mode('00000000-0000-4000-8000-000000000002','legacy_turn','0315 Moon legacy fixture')->>'mode','legacy_turn','Moon legacy fixture uses the audited operator path');
select is(atum.bot_api_operator_set_mode('00000000-0000-4000-8000-000000000003','legacy_turn','0315 Andy legacy fixture')->>'mode','legacy_turn','Andy legacy fixture uses the audited operator path');
select is((select count(*) from atum_private.bot_api_apps),2::bigint,'one authority row per registered app');
select ok(not exists(select 1 from unnest(array[
 'atum.bot_api_app_register(uuid)','atum.bot_api_token_put(uuid,text,text,timestamp with time zone,text,timestamp with time zone)',
 'atum.bot_api_token_authenticate(text,text)','atum.bot_api_token_revoke(uuid,text)','atum.bot_api_pairwise_id(uuid,text,text)',
 'atum.bot_api_ingress_admit(uuid,text,text,text,text,text,jsonb)','atum.bot_api_webhook_info(uuid)',
 'atum.bot_api_webhook_set(uuid,bigint,text,text,text[],boolean,integer)',
 'atum.bot_api_webhook_claim(uuid,text,integer)','atum.bot_api_webhook_complete(uuid,uuid,text,bigint,bigint,text,timestamp with time zone,text,integer)',
 'atum.bot_api_chat_resolve(uuid,bigint)','atum.bot_api_outbound_reserve(uuid,uuid,bigint,text,text,jsonb,text,text,integer)',
 'atum.bot_api_outbound_idempotency_lookup(uuid,text,text)','atum.bot_api_operator_set_mode(uuid,text,text)',
 'atum.bot_api_outbound_lease(uuid,uuid,text)','atum.bot_api_outbound_claim(uuid,text,integer)',
 'atum.bot_api_outbound_publish(uuid,uuid,uuid,text,bigint,text,text)','atum.bot_api_media_fetch(uuid,text)',
 'atum.bot_api_media_resolve_path(text)','atum.bot_api_ratelimit_check(uuid,text,text,integer)',
 'atum.bot_api_failed_token_ratelimit_check(text,text,integer)',
 'atum.bot_api_access_revoke(uuid)','atum.bot_api_prune(timestamp with time zone,integer)']) signature
 where to_regprocedure(signature) is null),'every authoritative v1.1 SQL signature exists exactly');
select ok(has_function_privilege('service_role','atum.bot_api_webhook_info(uuid)','execute')
 and has_function_privilege('service_role','atum.bot_api_chat_resolve(uuid,bigint)','execute')
 and has_function_privilege('service_role','atum.bot_api_media_resolve_path(text)','execute')
 and has_function_privilege('service_role','atum.bot_api_outbound_claim(uuid,text,integer)','execute')
 and has_function_privilege('service_role','atum.bot_api_operator_set_mode(uuid,text,text)','execute')
 and not has_function_privilege('authenticated','atum.bot_api_media_resolve_path(text)','execute'),
 'new read and claim RPCs are service-role only');
select ok(not has_table_privilege('service_role','atum_private.bot_api_webhooks','select'),
 'service_role cannot read the plaintext webhook table directly');

select is(atum.bot_api_token_put('00000000-0000-4000-8000-000000000002','ABCDEF123456',repeat('a',64))->>'prefix','atum_ABCDEF123456','token stores nonsecret prefix');
select is(atum.bot_api_token_authenticate('ABCDEF123456',repeat('a',64))->>'app_id','00000000-0000-4000-8000-000000000002','digest authenticates the owning app');
select is((select digest from atum_private.bot_api_tokens limit 1),repeat('a',64),'only the supplied SHA-256 digest is stored');
select lives_ok($$select atum.bot_api_token_put('00000000-0000-4000-8000-000000000002','KEEPER123456',repeat('c',64))$$,'a second independent token can stay live');
select lives_ok($$select atum.bot_api_token_put('00000000-0000-4000-8000-000000000002','ROTATE123456',repeat('b',64),null,'ABCDEF123456',clock_timestamp()+interval '24 hours')$$,'rotation installs an independent digest and bounded named overlap');
select ok((select revoke_after is not null from atum_private.bot_api_tokens where key_id='ABCDEF123456'),'rotation schedules only its named predecessor');
select is((select revoke_after from atum_private.bot_api_tokens where key_id='KEEPER123456'),null,'rotation leaves other live keys untouched');
select lives_ok($$select atum.bot_api_token_put('00000000-0000-4000-8000-000000000002','ZERONEW12345',repeat('d',64),null,'KEEPER123456',null)$$,'zero-overlap rotation is one atomic token_put');
select ok((select revoked_at is not null from atum_private.bot_api_tokens where key_id='KEEPER123456'),'zero-overlap rotation immediately revokes only its named predecessor');
select is((select revoked_at from atum_private.bot_api_tokens where key_id='ROTATE123456'),null,'zero-overlap rotation leaves the other live key untouched');
select ok(atum.bot_api_token_revoke('00000000-0000-4000-8000-000000000002','ABCDEF123456'),'token revokes');
select throws_ok($$select atum.bot_api_token_authenticate('ABCDEF123456',repeat('a',64))$$,'42501','bot_api_unauthorized','a revoked token is rejected');
select is((select count(*) from atum_private.bot_api_operator_audit where action in('token_issue','token_rotate','token_revoke')),5::bigint,'token operator actions are audited');
select ok((select prosrc like '%bot_api_constant_time_equal%' from pg_proc where oid='atum.bot_api_token_authenticate(text,text)'::regprocedure),'token authentication uses the constant-time digest comparator');

create temporary table pairwise(person bigint,bot bigint,group_id bigint);
insert into pairwise select
 atum.bot_api_pairwise_id('00000000-0000-4000-8000-000000000002','person','person:one'),
 atum.bot_api_pairwise_id('00000000-0000-4000-8000-000000000002','bot','bot:00000000-0000-4000-8000-000000000002'),
 atum.bot_api_pairwise_id('00000000-0000-4000-8000-000000000002','group','room:one');
select ok((select person between 1 and 4503599627370495 from pairwise),'person pairwise id is in the 52-bit CSPRNG range');
select ok((select bot between 1 and 4503599627370495 from pairwise),'bot pairwise id is in the 52-bit CSPRNG range');
select ok((select group_id between -4503599627370495 and -1 from pairwise),'group pairwise id is the negative random form');
select ok((select abs(person)<>abs(bot) and abs(person)<>abs(group_id) and abs(bot)<>abs(group_id) from pairwise),'all pairwise kinds share one collision domain by magnitude');
select is(atum.bot_api_pairwise_id('00000000-0000-4000-8000-000000000002','person','person:one'),(select person from pairwise),'pairwise id is stable');
select throws_ok($$select atum.bot_api_pairwise_id('00000000-0000-4000-8000-000000000002','bot','wrong')$$,'22023','bot_api_invalid','bot kind requires bot:<bot_id>');
select ok((select prosrc like '%gen_random_bytes(7)%' and prosrc not like '%next_pairwise%' from pg_proc where oid='atum.bot_api_pairwise_id(uuid,text,text)'::regprocedure),'pairwise allocation uses CSPRNG rather than a counter');

create temporary table legacy as select atum.bot_api_ingress_admit('00000000-0000-4000-8000-000000000003','client_sync','legacy-room','legacy-event','message','legacy-room','{"sender_principal_ref":"person:legacy","timestamp":1792994400,"kind":"text","text":"ignored"}') item;
select is((select item->>'mode' from legacy),'legacy_turn','legacy admission freezes legacy mode');
select is((select item->>'update' from legacy),null,'legacy admission returns no Update');
select is((select count(*) from atum_private.bot_api_deliveries),0::bigint,'legacy admission stores no delivery payload');
select ok(not exists(select 1 from information_schema.columns where table_schema='atum_private' and table_name like 'bot_api_%' and column_name in('sealed_payload','payload_sha256')),'sealed payload machinery is absent');
select ok(to_regclass('atum_private.bot_api_callbacks') is null and to_regclass('atum_private.bot_api_transport_states') is null,'callback and transport-state tables are absent');
select ok(to_regprocedure('atum.bot_api_cutover(uuid,bigint,text)') is null and to_regprocedure('atum.bot_api_transport_state_set(uuid,bigint,text,text)') is null,'cutover and transport-state RPCs are absent');

select is(atum.bot_api_operator_set_mode('00000000-0000-4000-8000-000000000002','bot_api','Moon cutover')->>'mode','bot_api','audited operator action activates Bot API mode');
select is((select count(*) from atum_private.bot_api_operator_audit where action='mode_set'),3::bigint,'fixture and activation transport mode changes are audited');
select lives_ok($$select atum.app_bot_host_add('0315 test','31500000-0000-4000-8000-000000000001',repeat('f',64))$$,'host credential fixture registers');
select is((select x->>'transport_mode' from jsonb_array_elements(atum.app_bot_host_bots('31500000-0000-4000-8000-000000000001',repeat('f',64))->'bots') x where x->>'slug'='moon'),'bot_api','authenticated host catalog exposes transport mode');
select is((select x->>'bot_id' from jsonb_array_elements(atum.app_bot_host_bots('31500000-0000-4000-8000-000000000001',repeat('f',64))->'bots') x where x->>'slug'='moon'),'00000000-0000-4000-8000-000000000002','authenticated host catalog exposes Bot API bot id');
create temporary table intake as select atum.bot_api_ingress_admit('00000000-0000-4000-8000-000000000002','client_sync','room-one','event-one','message','room-one','{"sender_principal_ref":"person:sender","display_name":"  Ada  ","timestamp":1792994400,"kind":"text","text":"hello"}') item;
select is((select item->>'duplicate' from intake),'false','first draft admits atomically');
select is((select item#>>'{update,message,text}' from intake),'hello','database constructs the Update from the draft');
select is((select item#>>'{update,message,chat,first_name}' from intake),'Ada','sanitised display identity reaches chat and sender');
select is((select (item#>>'{update,message,message_id}')::bigint from intake),1::bigint,'first inbound message id is per-chat');
select is((select item->'update' from intake),(select public_update from atum_private.bot_api_admissions where event_ref='event-one'),'returned and persisted Update are identical');
select is((select exact_body from atum_private.bot_api_deliveries),(select public_update::text from atum_private.bot_api_admissions where event_ref='event-one'),'delivery stores exact Update body');
select is((select exact_body_sha256 from atum_private.bot_api_deliveries),(select encode(extensions.digest(convert_to(exact_body,'UTF8'),'sha256'),'hex') from atum_private.bot_api_deliveries),'exact body digest matches stored bytes');
select is(atum.bot_api_ingress_admit('00000000-0000-4000-8000-000000000002','client_sync','room-one','event-one','message','room-one','{"sender_principal_ref":"person:sender","timestamp":1792994400,"kind":"text","text":"different"}')->>'duplicate','true','duplicate admission returns the winner');
select is((select count(*) from atum_private.bot_api_admissions where event_ref='event-one'),1::bigint,'duplicate source stores one admission');
select throws_ok($$select atum.bot_api_ingress_admit('00000000-0000-4000-8000-000000000002','appservice','r','e','message','r','{}')$$,'22023','bot_api_invalid','client_sync is the only ingress transport');
select throws_ok($$select atum.bot_api_ingress_admit('00000000-0000-4000-8000-000000000002','client_sync','r','e','callback','r','{}')$$,'22023','bot_api_invalid','callback ingress is cut');
create temporary table fallback_name as select atum.bot_api_ingress_admit('00000000-0000-4000-8000-000000000002','client_sync','room-fallback','event-fallback','message','room-fallback','{"sender_principal_ref":"person:fallback","display_name":"   ","timestamp":1792994400,"kind":"text","text":"hello"}') item;
select is((select item#>>'{update,message,from,first_name}' from fallback_name),'Atum user','empty display identity alone uses the fallback');

create temporary table second_intake as select atum.bot_api_ingress_admit('00000000-0000-4000-8000-000000000002','client_sync','room-one','event-two','message','room-one','{"sender_principal_ref":"person:sender","timestamp":1792994401,"kind":"text","text":"reply","reply_source_event_ref":"event-one"}') item;
select is((select item#>>'{update,message,message_id}' from second_intake),'2','message sequence advances within a chat');
select is((select item#>>'{update,message,reply_to_message,message_id}' from second_intake),'1','eligible reply is embedded once');
select ok((select not ((item#>'{update,message,reply_to_message}')?'reply_to_message') from second_intake),'reply object is non-recursive');

create temporary table photo_intake as select atum.bot_api_ingress_admit('00000000-0000-4000-8000-000000000002','client_sync','room-photo','event-photo','message','room-photo','{"sender_principal_ref":"person:photo","display_name":"Photo User","timestamp":1792994402,"kind":"photo","caption":"cap","photo":[{"object_ref":"bot-api-ingress/00000000-0000-4000-8000-000000000002/small01234567890.jpg","sha256":"1111111111111111111111111111111111111111111111111111111111111111","mime":"image/jpeg","size":100,"width":10,"height":10},{"object_ref":"bot-api-ingress/00000000-0000-4000-8000-000000000002/large01234567890.jpg","sha256":"2222222222222222222222222222222222222222222222222222222222222222","mime":"image/jpeg","size":400,"width":20,"height":20}]}') item;
select ok((select item#>>'{update,message,photo,0,file_id}' from photo_intake)~'^file_[A-Za-z0-9_-]{16,192}$','photo draft gets a random public file id');
select ok((select item#>>'{update,message,photo,0,file_unique_id}' from photo_intake)~'^fu_[A-Za-z0-9_-]{16,192}$','photo draft gets an independent random unique id');
select is(jsonb_array_length((select item#>'{update,message,photo}' from photo_intake)),2,'every ascending ingress photo size enters the Update');
select ok((select bool_and(file_path~'\.(jpg|png|webp)$') from atum_private.bot_api_media where object_ref like 'bot-api-ingress/%'),'generated ingress media paths are extension-bearing');
select is((select count(*) from atum_private.bot_api_media where object_ref like 'bot-api-ingress/%'),2::bigint,'photo Update and all getFile media are registered atomically');
select ok((select bool_and(sha256 is not null) from atum_private.bot_api_media where object_ref like 'bot-api-ingress/%'),'ingress media keeps the host-verified digest');
select throws_ok($$select atum.bot_api_ingress_admit('00000000-0000-4000-8000-000000000002','client_sync','room-photo','event-photo-bad','message','room-photo','{"sender_principal_ref":"person:photo","timestamp":1792994403,"kind":"photo","photo":[{"object_ref":"bot-api-ingress/00000000-0000-4000-8000-000000000003/wrongapp01234567.jpg","sha256":"1111111111111111111111111111111111111111111111111111111111111111","mime":"image/jpeg","size":100,"width":10,"height":10}]}')$$,'22023','bot_api_invalid','ingress photo requires an app-scoped private object reference');

select is(atum.bot_api_webhook_info('00000000-0000-4000-8000-000000000002')->>'config_epoch','1','webhook read exposes the current epoch before mutation');
select is(atum.bot_api_webhook_info('00000000-0000-4000-8000-000000000002')#>>'{info,url}','','unset webhook info is Telegram-shaped');
insert into atum.app_versions(
  id,app_id,version,runtime_kind,runtime_base_url,protocol_version,config_digest,status,
  conformance_status,conformance_evidence_digest,conformance_checked_at,approved_at
) values(
  '31500000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000002',
  '0315.webhook.fixture','remote','https://moon.atumplatform.com',2,repeat('3',64),
  'approved','passed',repeat('4',64),clock_timestamp(),clock_timestamp()
);
update atum.apps set active_version_id='31500000-0000-4000-8000-000000000002'
where id='00000000-0000-4000-8000-000000000002';
create temporary table webhook_origin as select rtrim(v.runtime_base_url,'/')||'/hook' url
from atum.apps a join atum.app_versions v on v.id=a.active_version_id
where a.id='00000000-0000-4000-8000-000000000002';
create temporary table webset as select atum.bot_api_webhook_set('00000000-0000-4000-8000-000000000002',1,(select url from webhook_origin),'secret_123',array['message'],false,2) item;
select is((select (item->>'config_epoch')::bigint from webset),2::bigint,'webhook configuration advances its epoch');
select is((select item->>'resumed' from webset),'false','first webhook configuration returns a boolean resumed=false');
select is((select max_connections from atum_private.bot_api_webhooks),2,'webhook persists max_connections');
select is((select secret_token from atum_private.bot_api_webhooks),'secret_123','private webhook table stores the UTF-8 secret without app-layer encryption');
select is(atum.bot_api_webhook_info('00000000-0000-4000-8000-000000000002')#>>'{info,url}',(select url from webhook_origin),'webhook read returns endpoint state without returning its secret');
select ok(not (atum.bot_api_webhook_info('00000000-0000-4000-8000-000000000002')->'info')?'secret_token','webhook info never exposes the secret');
create temporary table claim as select (atum.bot_api_webhook_claim('00000000-0000-4000-8000-000000000002','host-a',1)->0) item;
select is((select item->>'endpoint' from claim),(select url from webhook_origin),'claim includes endpoint');
select is((select item->>'secret_token' from claim),'secret_123','claim includes delivery secret');
select is((select item->>'exact_body' from claim),(select exact_body from atum_private.bot_api_deliveries where delivery_id=(select (item->>'delivery_id')::uuid from claim)),'claim includes exact body');
select throws_ok($$select atum.bot_api_webhook_complete('00000000-0000-4000-8000-000000000002',(select (item->>'delivery_id')::uuid from claim),'host-a',0,2,'accepted',null,null,200)$$,'PT409','bot_api_lease_lost','stale fence cannot complete a claim');
select is(atum.bot_api_webhook_complete('00000000-0000-4000-8000-000000000002',(select (item->>'delivery_id')::uuid from claim),'host-a',(select (item->>'lease_fence')::bigint from claim),2,'retry',null,'server error',500)->>'state','retry','ordinary 5xx retries');
select ok((select next_attempt_at>updated_at and next_attempt_at<=updated_at+interval '10 minutes 1 second' from atum_private.bot_api_deliveries where delivery_id=(select (item->>'delivery_id')::uuid from claim)),'retry uses bounded jittered backoff');

update atum_private.bot_api_deliveries set next_attempt_at=clock_timestamp(),failure_started_at=clock_timestamp()-interval '2 hours 1 second' where delivery_id=(select (item->>'delivery_id')::uuid from claim);
drop table claim;create temporary table claim as select (atum.bot_api_webhook_claim('00000000-0000-4000-8000-000000000002','host-a',1)->0) item;
select is(atum.bot_api_webhook_complete('00000000-0000-4000-8000-000000000002',(select (item->>'delivery_id')::uuid from claim),'host-a',(select (item->>'lease_fence')::bigint from claim),2,'retry',null,'still failing',500)->>'state','terminal_not_received','continuous retry failure terminates after two hours');
drop table claim;create temporary table claim as select (atum.bot_api_webhook_claim('00000000-0000-4000-8000-000000000002','host-a',1)->0) item;
select ok((select item is not null from claim),'terminal_not_received unblocks the same chat lane');
select is(atum.bot_api_webhook_complete('00000000-0000-4000-8000-000000000002',(select (item->>'delivery_id')::uuid from claim),'host-a',(select (item->>'lease_fence')::bigint from claim),2,'retry',null,'gone',404)->>'state','paused','404 pauses endpoint and preserves head');
select is((select item from (select atum.bot_api_webhook_claim('00000000-0000-4000-8000-000000000002','host-b',8)->0 item) q),null,'paused endpoint yields no claims');
select is(atum.bot_api_operator_resume('00000000-0000-4000-8000-000000000002','fixed')->>'state','active','audited operator resume rearms backlog');
select is((select count(*) from atum_private.bot_api_operator_audit where action='endpoint_resume'),1::bigint,'operator resume is audited');

drop table claim;create temporary table claim as select (atum.bot_api_webhook_claim('00000000-0000-4000-8000-000000000002','host-a',1)->0) item;
update atum_private.bot_api_deliveries set attempt=5,failure_started_at=clock_timestamp()-interval '11 minutes' where delivery_id=(select (item->>'delivery_id')::uuid from claim);
select is(atum.bot_api_webhook_complete('00000000-0000-4000-8000-000000000002',(select (item->>'delivery_id')::uuid from claim),'host-a',(select (item->>'lease_fence')::bigint from claim),(select (item->>'config_epoch')::bigint from claim),'dead_letter',null,'bad request',400)->>'state','dead_letter','poison 400 dead-letters only after five attempts and ten minutes');
select is(atum.bot_api_operator_replay('00000000-0000-4000-8000-000000000002',(select (item->>'delivery_id')::uuid from claim),'manual replay')->>'update_id',(select item->>'update_id' from claim),'operator replay retains update id');
select is((select attempt from atum_private.bot_api_deliveries where delivery_id=(select (item->>'delivery_id')::uuid from claim)),0,'operator replay resets retry series');
select is((select count(*) from atum_private.bot_api_operator_audit where action='delivery_replay'),1::bigint,'operator replay is audited');

drop table claim;create temporary table claim as select (atum.bot_api_webhook_claim('00000000-0000-4000-8000-000000000002','host-a',1)->0) item;
select is(atum.bot_api_webhook_complete('00000000-0000-4000-8000-000000000002',(select (item->>'delivery_id')::uuid from claim),'host-a',(select (item->>'lease_fence')::bigint from claim),(select (item->>'config_epoch')::bigint from claim),'accepted',null,null,204)->>'state','accepted','any 2xx accepts a delivery');
select ok((select last_2xx_at is not null and paused_at is null from atum_private.bot_api_webhooks),'successful delivery resets endpoint pause/backoff');
select ok((atum.bot_api_health('00000000-0000-4000-8000-000000000002')-'bot_id'-'pending_count'-'oldest_pending_age_s'-'dead_letter_count'-'last_2xx_at'-'endpoint_state')='{}'::jsonb,'health is counts-only');
select is(atum.bot_api_operator_pause('00000000-0000-4000-8000-000000000002','maintenance')->>'state','paused','operator can pause the endpoint');
select is((select count(*) from atum_private.bot_api_operator_audit where action='endpoint_pause'),1::bigint,'operator pause is audited');
select is(atum.bot_api_webhook_set('00000000-0000-4000-8000-000000000002',4,(select url from webhook_origin),'secret_123',array['message'],false,2)->>'resumed','true','setting the same webhook resets pause and backoff');
create temporary table drop_target as select delivery_id,update_id from atum_private.bot_api_deliveries where state in('pending','retry') order by update_id limit 1;
select is(atum.bot_api_operator_drop('00000000-0000-4000-8000-000000000002',(select delivery_id from drop_target),'manual drop')->>'state','dead_letter','operator can explicitly drop a delivery');
select is((select count(*) from atum_private.bot_api_operator_audit where action='delivery_drop'),1::bigint,'operator drop is audited');

update atum_private.app_bots set state='active' where app_id='00000000-0000-4000-8000-000000000002';
update atum_private.app_bot_devices set ed25519=repeat('A',43),curve25519=repeat('B',43),published_at=clock_timestamp()
 where app_id='00000000-0000-4000-8000-000000000002' and generation=1;
select is(atum.bot_api_chat_resolve('00000000-0000-4000-8000-000000000002',(select (item#>>'{update,message,chat,id}')::bigint from intake))->>'room_ref','room-one','chat resolver returns the admitted Matrix room');
select is(atum.bot_api_chat_resolve('00000000-0000-4000-8000-000000000002',(select (item#>>'{update,message,chat,id}')::bigint from intake))->>'device_generation','1','chat resolver returns the current published bot-device generation');
select throws_ok($$select atum.bot_api_chat_resolve('00000000-0000-4000-8000-000000000002',4503599627370495)$$,'22023','bot_api_not_found','unknown and wrong-app chat ids are indistinguishable');

create temporary table outbound as select atum.bot_api_outbound_reserve('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000002',777,'room-out','sendMessage','{"chat_id":777,"text":"hello"}',repeat('e',64),'103:0',3) item;
select is((select item->>'bot_id' from outbound),'00000000-0000-4000-8000-000000000002','reserve binds bot id');
select is((select item#>>'{message,text}' from outbound),'hello','reserve returns durable Message');
select is((select request->>'text' from atum_private.bot_api_outbound where id=(select (item->>'outbound_id')::uuid from outbound)),'hello','reserve persists parsed request');
select is((select message->>'message_id' from atum_private.bot_api_outbound where id=(select (item->>'outbound_id')::uuid from outbound)),(select item#>>'{message,message_id}' from outbound),'reserve persists the returned Message');
select ok((select item->>'matrix_txn_id' from outbound)~'^atum-bot-[A-Za-z0-9_-]{16,192}$','reserve creates stable Matrix transaction id');
select is(atum.bot_api_outbound_idempotency_lookup('00000000-0000-4000-8000-000000000002','103:0',repeat('e',64))->>'outbound_id',(select item->>'outbound_id' from outbound),'idempotency lookup returns the reservation before charging');
select is(atum.bot_api_outbound_idempotency_lookup('00000000-0000-4000-8000-000000000002','missing:0',repeat('e',64)),null::jsonb,'idempotency lookup returns null for a new key');
select is(atum.bot_api_outbound_reserve('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000002',777,'room-out','sendMessage','{"chat_id":777,"text":"hello"}',repeat('e',64),'103:0',3)->>'duplicate','true','text idempotency key replays');
select throws_ok($$select atum.bot_api_outbound_reserve('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000002',777,'room-out','sendMessage','{"chat_id":777,"text":"different"}',repeat('f',64),'103:0',3)$$,'PT409','bot_api_idempotency_conflict','same text key with another digest conflicts');
select throws_ok($$select atum.bot_api_outbound_reserve('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000003',777,'room-out','sendMessage','{"text":"x"}',repeat('e',64),null,3)$$,'22023','bot_api_invalid','reserve rejects wrong bot id');
create temporary table outbound_lease as select atum.bot_api_outbound_lease('00000000-0000-4000-8000-000000000002',(select (item->>'outbound_id')::uuid from outbound),'publisher') item;
select is((select item->>'method' from outbound_lease),'sendMessage','outbound lease includes method');
select is((select item#>>'{request,text}' from outbound_lease),'hello','outbound lease includes full request');
select is((select item#>>'{message,text}' from outbound_lease),'hello','outbound lease includes reserved Message');
select is((select item->>'admitted_room_ref' from outbound_lease),'room-out','outbound lease includes admitted room');
select throws_ok($$select atum.bot_api_outbound_publish('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000003',(select (item->>'outbound_id')::uuid from outbound),'publisher',(select (item->>'lease_fence')::bigint from outbound_lease),'confirmed','$event')$$,'PT409','bot_api_lease_lost','publish fences wrong bot id');
select is(atum.bot_api_outbound_publish('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000002',(select (item->>'outbound_id')::uuid from outbound),'publisher',(select (item->>'lease_fence')::bigint from outbound_lease),'confirmed','$event')->>'state','confirmed','current bot/owner/fence publishes');

create temporary table photo_outbound as select atum.bot_api_outbound_reserve(
 '00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000002',778,'room-photo-out','sendPhoto',
 jsonb_build_object('chat_id',778,'photo_sizes',jsonb_build_array(jsonb_build_object('object_ref','bot-api-objects/photo.final.jpg','sha256',repeat('1',64),'mime','image/jpeg','size',100,'width',10,'height',10))),
 repeat('1',64),'104:0',3) item;
select ok((select item#>>'{message,photo,0,file_id}' from photo_outbound)~'^file_[A-Za-z0-9_-]{16,192}$','outbound reserve generates the public file id in SQL');
select ok((select item#>>'{message,photo,0,file_unique_id}' from photo_outbound)~'^fu_[A-Za-z0-9_-]{16,192}$','outbound reserve generates the independent unique id in SQL');
select is((select object_ref from atum_private.bot_api_media where file_id=(select item#>>'{message,photo,0,file_id}' from photo_outbound)),'bot-api-objects/photo.final.jpg','outbound media registration is atomic with reservation');
select throws_ok($$select atum.bot_api_outbound_reserve('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000002',778,'room-photo-out','sendPhoto','{"photo_sizes":[{"file_id":"caller-owned","file_unique_id":"caller-owned","width":10,"height":10,"file_size":100}]}',repeat('2',64),null,3)$$,'22023','bot_api_invalid','outbound media refuses caller-supplied public ids');

create temporary table action_outbound as select atum.bot_api_outbound_reserve('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000002',779,'room-action','sendChatAction','{"chat_id":779,"action":"typing"}',repeat('3',64),'105:0',3) item;
select ok(not (select item?'message' from action_outbound),'sendChatAction reservation omits the optional Message instead of returning null');
select is(atum.bot_api_outbound_reserve('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000002',779,'room-action','sendChatAction','{"chat_id":779,"action":"typing"}',repeat('4',64),'105:1',3)->>'outbound_id',(select item->>'outbound_id' from action_outbound),'a pending duplicate typing action coalesces onto one row');
select is((select count(*) from atum_private.bot_api_outbound where chat_id=779 and method='sendChatAction'),1::bigint,'typing coalescing stores one pending action');
update atum_private.bot_api_outbound set created_at=clock_timestamp()-interval '2 seconds' where id=(select (item->>'outbound_id')::uuid from photo_outbound);
update atum_private.bot_api_outbound set created_at=clock_timestamp()-interval '1 second' where id=(select (item->>'outbound_id')::uuid from action_outbound);
create temporary table outbound_claim as select atum.bot_api_outbound_claim('00000000-0000-4000-8000-000000000002','batch-publisher',2) item;
select is(jsonb_array_length((select item from outbound_claim)),2,'normal outbound claim returns a bounded lease batch');
select is((select item#>>'{0,outbound_id}' from outbound_claim),(select item->>'outbound_id' from photo_outbound),'outbound claim leases the oldest reservation first');
select ok(((select item->0 from outbound_claim)-array['outbound_id','app_id','bot_id','chat_id','admitted_room_ref','method','request','message','matrix_transaction_id','device_generation','lease_owner','lease_fence','lease_expires_at'])='{}'::jsonb,'outbound claim returns the full lease shape');
select ok(not (select (item->1)?'message' from outbound_claim),'sendChatAction claim omits the optional Message instead of returning null');
select is(atum.bot_api_outbound_publish('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000002',(select (item#>>'{0,outbound_id}')::uuid from outbound_claim),'batch-publisher',(select (item#>>'{0,lease_fence}')::bigint from outbound_claim),'confirmed','$photo')->>'state','confirmed','batch-claimed outbound publishes through the same fence');
create temporary table action_publish as select atum.bot_api_outbound_publish('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000002',(select (item#>>'{1,outbound_id}')::uuid from outbound_claim),'batch-publisher',(select (item#>>'{1,lease_fence}')::bigint from outbound_claim),'failed',null) item;
select is((select item->>'state' from action_publish),'failed','batch claim includes later reservations after the oldest');
select ok(not (select item?'message_id' from action_publish),'sendChatAction publish omits the optional message id instead of returning null');

create temporary table typing_head as select atum.bot_api_outbound_reserve('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000002',781,'room-typing-lane','sendChatAction','{"chat_id":781,"action":"typing"}',repeat('7',64),'107:0',3) item;
create temporary table typing_reply as select atum.bot_api_outbound_reserve('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000002',781,'room-typing-lane','sendMessage','{"chat_id":781,"text":"reply"}',repeat('8',64),'107:1',3) item;
update atum_private.bot_api_outbound set created_at=clock_timestamp()-interval '2 seconds' where id=(select (item->>'outbound_id')::uuid from typing_head);
create temporary table typing_lane_claim as select atum.bot_api_outbound_claim('00000000-0000-4000-8000-000000000002','typing-publisher',2) item;
select is(jsonb_array_length((select item from typing_lane_claim)),2,'typing never blocks the real reply behind it');
select ok((select bool_and((lease->>'lease_expires_at')::timestamptz<=clock_timestamp()+interval '10 seconds') from jsonb_array_elements((select item from typing_lane_claim)) lease where lease->>'method'='sendChatAction'),'typing lease expires within ten seconds of reservation');
select is(atum.bot_api_outbound_publish('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000002',(select (lease->>'outbound_id')::uuid from jsonb_array_elements((select item from typing_lane_claim)) lease where lease->>'method'='sendChatAction'),'typing-publisher',(select (lease->>'lease_fence')::bigint from jsonb_array_elements((select item from typing_lane_claim)) lease where lease->>'method'='sendChatAction'),'unknown',null)->>'state','failed','an uncertain typing publish is immediately terminal');
select is(atum.bot_api_outbound_publish('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000002',(select (lease->>'outbound_id')::uuid from jsonb_array_elements((select item from typing_lane_claim)) lease where lease->>'method'='sendMessage'),'typing-publisher',(select (lease->>'lease_fence')::bigint from jsonb_array_elements((select item from typing_lane_claim)) lease where lease->>'method'='sendMessage'),'confirmed','$typing-reply')->>'state','confirmed','the reply behind typing publishes independently');

create temporary table expired_action as select atum.bot_api_outbound_reserve('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000002',782,'room-expired-action','sendChatAction','{"chat_id":782,"action":"typing"}',repeat('9',64),'108:0',3) item;
update atum_private.bot_api_outbound set created_at=clock_timestamp()-interval '11 seconds' where id=(select (item->>'outbound_id')::uuid from expired_action);
select throws_ok($$select atum.bot_api_outbound_lease('00000000-0000-4000-8000-000000000002',(select (item->>'outbound_id')::uuid from expired_action),'typing-publisher')$$,'PT409','bot_api_not_reservable','typing cannot be leased after its ten-second lifetime');
select is(atum.bot_api_outbound_claim('00000000-0000-4000-8000-000000000002','typing-publisher',1),'[]'::jsonb,'the normal claim sweep omits expired typing');
select is((select state from atum_private.bot_api_outbound where id=(select (item->>'outbound_id')::uuid from expired_action)),'failed','an expired typing row is terminal');

create temporary table lane_head as select atum.bot_api_outbound_reserve('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000002',780,'room-lane','sendMessage','{"chat_id":780,"text":"first"}',repeat('5',64),'106:0',3) item;
create temporary table lane_tail as select atum.bot_api_outbound_reserve('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000002',780,'room-lane','sendMessage','{"chat_id":780,"text":"second"}',repeat('6',64),'106:1',3) item;
create temporary table lane_claim as select atum.bot_api_outbound_claim('00000000-0000-4000-8000-000000000002','lane-publisher',2) item;
select is(jsonb_array_length((select item from lane_claim)),1,'only the lowest non-terminal row in a chat lane is claimable');
select is((select item#>>'{0,outbound_id}' from lane_claim),(select item->>'outbound_id' from lane_head),'the lane head is ordered by creation time');
select is(atum.bot_api_outbound_publish('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000002',(select (item#>>'{0,outbound_id}')::uuid from lane_claim),'lane-publisher',(select (item#>>'{0,lease_fence}')::bigint from lane_claim),'unknown',null)->>'state','unknown','an uncertain publish remains the lane head');
select ok((select next_attempt_at>=updated_at+interval '1 second' from atum_private.bot_api_outbound where id=(select (item->>'outbound_id')::uuid from lane_head)),'uncertain publish uses the one-second first retry backoff');
select is(atum.bot_api_outbound_claim('00000000-0000-4000-8000-000000000002','lane-publisher',2),'[]'::jsonb,'backoff prevents an immediate retry and keeps the tail blocked');
update atum_private.bot_api_outbound set attempt=7,next_attempt_at=clock_timestamp() where id=(select (item->>'outbound_id')::uuid from lane_head);
drop table lane_claim;create temporary table lane_claim as select atum.bot_api_outbound_claim('00000000-0000-4000-8000-000000000002','lane-publisher',2) item;
select is(atum.bot_api_outbound_publish('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000002',(select (item#>>'{0,outbound_id}')::uuid from lane_claim),'lane-publisher',(select (item#>>'{0,lease_fence}')::bigint from lane_claim),'unknown',null)->>'state','failed','the eighth uncertain attempt caps the lane head at failed');
drop table lane_claim;create temporary table lane_claim as select atum.bot_api_outbound_claim('00000000-0000-4000-8000-000000000002','lane-publisher',2) item;
select is((select item#>>'{0,outbound_id}' from lane_claim),(select item->>'outbound_id' from lane_tail),'terminal failure unblocks the next row in the chat lane');
select is(atum.bot_api_outbound_publish('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000002',(select (item#>>'{0,outbound_id}')::uuid from lane_claim),'lane-publisher',(select (item#>>'{0,lease_fence}')::bigint from lane_claim),'confirmed','$lane-tail')->>'state','confirmed','the unblocked tail publishes normally');

create temporary table photo_media as select item#>>'{message,photo,0,file_id}' file_id from photo_outbound;
select is(atum.bot_api_media_fetch('00000000-0000-4000-8000-000000000002',(select file_id from photo_media))->>'chat_id','778','getFile media read resolves its authoritative chat without caller input');
create temporary table photo_path as select file_path from atum_private.bot_api_media where file_id=(select file_id from photo_media);
select is(atum.bot_api_media_resolve_path((select file_path from photo_path))->>'object_ref','bot-api-objects/photo.final.jpg','capability path resolves storage media after expiry/revocation checks');
select is(atum.bot_api_media_resolve_path((select file_path from photo_path))->>'chat_id','778','capability path resolves the owning chat');
update atum_private.bot_api_media set expires_at=clock_timestamp()-interval '1 second' where file_id=(select file_id from photo_media);
select throws_ok($$select atum.bot_api_media_fetch('00000000-0000-4000-8000-000000000002',(select file_id from photo_media))$$,'22023','bot_api_file_expired','expired getFile media has its authoritative error');
select throws_ok($$select atum.bot_api_media_resolve_path((select file_path from photo_path))$$,'22023','bot_api_file_expired','expired capability paths are denied by the database');

select is((select count(*) from generate_series(1,3) g where (atum.bot_api_ratelimit_check('00000000-0000-4000-8000-000000000003','chat_send','chat-one',1)->>'allowed')::boolean),3::bigint,'per-chat send bucket admits a three-message burst');
create temporary table chat_one_fourth as select atum.bot_api_ratelimit_check('00000000-0000-4000-8000-000000000003','chat_send','chat-one',1) item;
select is((select item->>'allowed' from chat_one_fourth),'false','per-chat send bucket refuses an immediate fourth message');
select is((select item->>'retry_after' from chat_one_fourth),'1','per-chat rate limit returns retry_after 1 after the burst');
select is((select tokens::integer from atum_private.bot_api_rate_limits where app_id='00000000-0000-4000-8000-000000000003' and bucket='chat_send_minute' and subject='chat-one'),17,'per-chat minute ceiling retains seventeen sends after the burst');
delete from atum_private.bot_api_rate_limits where app_id='00000000-0000-4000-8000-000000000003' and bucket like 'chat_send_%';
select is((select count(*) from generate_series(1,30) g where (atum.bot_api_ratelimit_check('00000000-0000-4000-8000-000000000003','chat_send','bot-chat-'||g,1)->>'allowed')::boolean),30::bigint,'bot-wide send bucket admits thirty messages in one second');
select is(atum.bot_api_ratelimit_check('00000000-0000-4000-8000-000000000003','chat_send','chat-31',1)->>'allowed','false','bot-wide send bucket caps the thirty-first message per second');
select is(atum.bot_api_ratelimit_check('00000000-0000-4000-8000-000000000003','chat_action','chat-one',1)->>'allowed','true','typing has its own independent bucket');
select is(atum.bot_api_ratelimit_check('00000000-0000-4000-8000-000000000003','chat_action','chat-one',1)->>'allowed','false','typing is limited to one action per three seconds per chat');
select ok((atum.bot_api_ratelimit_check('00000000-0000-4000-8000-000000000003','chat_action','chat-one',1)->>'retry_after')::integer>=3,'typing returns its independent retry interval');
select is(atum.bot_api_failed_token_ratelimit_check('failed_token_key','bad-key',10)->>'allowed','true','failed-key bucket needs no app id');
select is(atum.bot_api_failed_token_ratelimit_check('failed_token_key','bad-key',1)->>'allowed','false','failed-key bucket refuses an exhausted key id');
select is(atum.bot_api_failed_token_ratelimit_check('failed_token_ip','203.0.113.9',20)->>'allowed','true','failed-IP bucket needs no app id');
select ok((atum.bot_api_failed_token_ratelimit_check('failed_token_ip','203.0.113.9',1)->>'retry_after')::integer>0,'failed-token rate limits return retry_after');

select is(atum.bot_api_access_revoke('00000000-0000-4000-8000-000000000002')->>'revoked','true','app access revocation is atomic');
select throws_ok($$select atum.bot_api_token_authenticate('ROTATE123456',repeat('b',64))$$,'42501','bot_api_unauthorized','app revocation rejects remaining token');
select is(atum.bot_api_health('00000000-0000-4000-8000-000000000002')->>'endpoint_state','revoked','health reports revoked endpoint without payload');
select ok(not exists(select 1 from information_schema.columns where table_schema='atum_private' and table_name like 'bot_api_%' and column_name like '%memory%'),'Bot API authority has no Atum memory columns');
select ok(not exists(select 1 from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname in('atum','atum_private') and p.proname like 'bot_api_%' and p.prosrc~*'ledger|proton'),'Bot API functions perform no Protons or ledger writes');
select ok(not exists(select 1 from pg_proc p join pg_namespace n on n.oid=p.pronamespace cross join lateral regexp_matches(p.prosrc,$r$raise exception '(bot_api_[a-z_]+)'$r$,'g') m where n.nspname in('atum','atum_private') and p.proname like 'bot_api_%' and m[1] not in('bot_api_unauthorized','bot_api_unknown_app','bot_api_invalid','bot_api_webhook_url_denied','bot_api_access_revoked','bot_api_id_exhausted','bot_api_stale_epoch','bot_api_lease_lost','bot_api_idempotency_conflict','bot_api_not_reservable','bot_api_file_forbidden','bot_api_file_expired','bot_api_rate_limited','bot_api_not_found')
  -- 0629: the host-only ingress cohort refusal never reaches the public Bot API surface (the host route maps it to 403).
  and not (p.proname='bot_api_ingress_admit' and m[1]='bot_api_sender_not_admitted')),'every raised Bot API code belongs to the v1.1 enum');

select ok((atum.bot_api_prune(clock_timestamp()+interval '31 days',10000)->>'terminal_deleted')::integer>0,'prune reports terminal delivery deletion');
select ok((select count(*) from atum_private.bot_api_failed_token_rate_limits)=0,'prune removes failed-token rows idle for more than one hour');
select is((select count(*) from atum_private.bot_api_deliveries),0::bigint,'prune removes terminal deliveries');
select is((select count(*) from atum_private.bot_api_admissions),0::bigint,'prune removes admissions after the hash window');
select is((select count(*) from atum_private.bot_api_media),0::bigint,'prune removes expired/revoked media');
select is((select count(*) from atum_private.bot_api_outbound),0::bigint,'prune removes terminal outbound operations');

select * from finish();
rollback;
