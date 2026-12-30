begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

-- REQ-TEAMSPACE-SLACK-UX-NAMED-BOT-01 P0 (plan 5.2): one private welcome per incarnation.
select ok(has_function_privilege('service_role','atum.company_private_cos_greeting_claim(uuid,text,uuid,jsonb)','execute')
  and has_function_privilege('service_role','atum.company_private_cos_greeting_published(uuid,text,uuid,jsonb,jsonb)','execute')
  and not has_function_privilege('authenticated','atum.company_private_cos_greeting_claim(uuid,text,uuid,jsonb)','execute')
  and not has_function_privilege('anon','atum.company_private_cos_greeting_published(uuid,text,uuid,jsonb,jsonb)','execute'),
  'the welcome repair RPCs are service-only');
select ok(not has_table_privilege('service_role','atum_private.company_private_cos_greetings','select,insert,update,delete'),
  'the device binding is server-owned storage: no client-facing grant reaches it');

-- >>> fixture: the 0395 suite's path to one bound, ready pair (sets w.controller, w.executor, w.incarnation)
select set_config('w.issuer','https://welcome-repair.test/'||gen_random_uuid(),true);
create temp table w_people(name text primary key,id uuid) on commit drop;
insert into w_people select n,(atum.matrix_resolve_principal(
  current_setting('w.issuer'),'w0625'||n||replace(gen_random_uuid()::text,'-',''))->>'principal')::uuid
  from unnest(array['owner','member']) n;
create function pg_temp.p(text) returns uuid language sql as $$
  select id from w_people where name=$1
$$;
select atum.matrix_human_user_record(pg_temp.p('member'),current_setting('w.issuer'),
  (select subject from atum.principal_identities where principal=pg_temp.p('member')
    and issuer=current_setting('w.issuer')),'@w0625_member:matrix.invalid');
select set_config('w.company',atum.company_workspace_command_v11(pg_temp.p('owner'),'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Welcome repair'))#>>'{company,id}',true);
insert into atum_private.company_memberships(
  company,member,role,state,invited_by,accepted_at,admission_epoch)
values(current_setting('w.company')::uuid,pg_temp.p('member'),'member','active',
  pg_temp.p('owner'),clock_timestamp(),1);
select set_config('w.incarnation',atum.company_private_cos_ensure(pg_temp.p('member'),
  current_setting('w.company')::uuid,jsonb_build_object('schemaVersion',1,
    'requestId',gen_random_uuid(),'action','ensure','trigger','dm_open'))#>>'{pair,membershipIncarnation}',true);
select set_config('w.controller',gen_random_uuid()::text,true);
insert into atum_private.cloud_controllers(id) values(current_setting('w.controller')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
  values(current_setting('w.controller')::uuid,repeat('7',64));
update atum_private.company_private_cos_identity_jobs set controller=current_setting('w.controller')::uuid
  where membership_incarnation=current_setting('w.incarnation')::uuid;
select set_config('w.executor',(select executor::text from atum_private.company_private_cos_identity_jobs
  where membership_incarnation=current_setting('w.incarnation')::uuid),true);
select atum.company_private_cos_identity_provisioned(
  current_setting('w.controller')::uuid,repeat('7',64),current_setting('w.executor')::uuid,
  jsonb_build_object('schemaVersion',1,'membershipIncarnation',current_setting('w.incarnation'),
    'issuer',current_setting('w.issuer'),'masUser','W0625PRIVATECOS',
    'matrixUser','@w0625-private-cos:matrix.invalid'));
select atum.company_channel_manager_assign(current_setting('w.controller')::uuid,repeat('7',64),
  current_setting('w.issuer'),'W0625ROOMMANAGER','@w0625-room-manager:matrix.invalid');
update atum_private.company_channel_manager set session_state='active',trust='active',
  session_id='W0625ROOMMANAGERSESSION',session_expires=clock_timestamp()+interval '1 hour';
select atum.company_private_cos_room_plan(
  current_setting('w.controller')::uuid,repeat('7',64),current_setting('w.executor')::uuid,
  jsonb_build_object('schemaVersion',1,'membershipIncarnation',current_setting('w.incarnation')));
select atum.company_private_cos_identity_bound(
  current_setting('w.controller')::uuid,repeat('7',64),current_setting('w.executor')::uuid,
  jsonb_build_object('schemaVersion',1,'membershipIncarnation',current_setting('w.incarnation'),
    'issuer',current_setting('w.issuer'),'masUser','W0625PRIVATECOS',
    'matrixUser','@w0625-private-cos:matrix.invalid','roomId','!w0625-private:matrix.invalid',
    'profileDigest',repeat('a',64)));
update atum_private.company_private_cos_pairs set state='ready'
  where membership_incarnation=current_setting('w.incarnation')::uuid;
-- <<< fixture

select set_config('w.request',gen_random_uuid()::text,true);
select set_config('w.ack',gen_random_uuid()::text,true);
create function pg_temp.claim_input(p_request uuid) returns jsonb language sql as $$
  select jsonb_build_object('schemaVersion',1,'requestId',p_request,
    'membershipIncarnation',current_setting('w.incarnation')::uuid)
$$;
create function pg_temp.claim(p_request uuid) returns jsonb language sql as $$
  select atum.company_private_cos_greeting_claim(current_setting('w.controller')::uuid,repeat('7',64),
    current_setting('w.executor')::uuid,pg_temp.claim_input(p_request))
$$;
create function pg_temp.legacy_claim(p_request uuid) returns jsonb language sql as $$
  select atum.company_private_cos_controller(current_setting('w.controller')::uuid,repeat('7',64),
    current_setting('w.executor')::uuid,'greeting',pg_temp.claim_input(p_request))
$$;
create function pg_temp.ack(p_event text,p_verified jsonb) returns jsonb language sql as $$
  select atum.company_private_cos_greeting_published(current_setting('w.controller')::uuid,repeat('7',64),
    current_setting('w.executor')::uuid,jsonb_build_object('schemaVersion',1,
      'requestId',current_setting('w.ack')::uuid,'membershipIncarnation',current_setting('w.incarnation')::uuid,
      'intentId',(select intent from atum_private.company_private_cos_greetings
        where membership_incarnation=current_setting('w.incarnation')::uuid),'publishedEventId',p_event),p_verified)
$$;
-- The greeting row as one comparable value: state/count/event/device.
create function pg_temp.row_state() returns text language sql as $$
  select state||'/'||publication_count||'/'||coalesce(published_event,'-')||'/'||coalesce(device,'-')
    from atum_private.company_private_cos_greetings
    where membership_incarnation=current_setting('w.incarnation')::uuid
$$;
-- Exactly what the host sends for a claimed intent (desktop company-ai-sdk publishCompanyPrivateCosGreeting),
-- as the Shell reports it after reading that exact event; p_patch overrides single facts.
create function pg_temp.welcome(p_claim jsonb,p_event text,p_patch jsonb default '{}') returns jsonb language sql as $$
  select jsonb_build_object('schemaVersion',1,'roomId','!w0625-private:matrix.invalid','eventId',p_event,
    'senderUserId',p_claim#>>'{agentPill,userId}','eventType','m.room.message','messageType','m.text',
    'body',(p_claim->>'text')||E'\n\n'||(p_claim#>>'{link,title}')||': '||(p_claim#>>'{link,url}'),
    'formattedBody',replace(p_claim->>'text','@Chief of Staff',
      '<a href="'||(p_claim#>>'{agentPill,href}')||'">@Chief of Staff</a>')
      ||'<br><br><a href="'||(p_claim#>>'{link,url}')||'">'||(p_claim#>>'{link,title}')||'</a>',
    'mentionedUserIds',jsonb_build_array(p_claim#>>'{mention,userId}'),'redacted',false)||p_patch
$$;
-- This company's board URL and its deterministic getting-started card (0395:1997-2010).
create function pg_temp.board_url() returns text language sql as $$
  select 'https://atumplatform.com/#atum-board/'||company::text||'/'||id::text
    from atum_private.company_boards where company=current_setting('w.company')::uuid
$$;
create function pg_temp.card_id() returns uuid language sql as $$
  select md5('atum.company-board.welcome/2:card:'||current_setting('w.company')||':getting_started')::uuid
$$;

-- Fresh pair: one intent, re-issued unchanged, bound to the identity job's device.
select set_config('w.claim',pg_temp.claim(current_setting('w.request')::uuid)::text,true);
select ok(current_setting('w.claim')::jsonb->'claimed'='true'::jsonb
    and current_setting('w.claim')::jsonb->>'resource'='greeting'
    and current_setting('w.claim')::jsonb->>'requestId'=current_setting('w.request')
    and current_setting('w.claim')::jsonb->>'executorId'=current_setting('w.executor')
    and current_setting('w.claim')::jsonb->>'text'=
      'Welcome! I’m your private Chief of Staff—ask @Chief of Staff here, or open your company board.'
    and current_setting('w.claim')::jsonb#>>'{mention,userId}'='@w0625_member:matrix.invalid'
    and current_setting('w.claim')::jsonb#>>'{agentPill,userId}'='@w0625-private-cos:matrix.invalid',
  'a fresh pair is issued the frozen 0395 welcome intent');
-- A new company is seeded with its getting-started card, so the first claim links that card.
select is((current_setting('w.claim')::jsonb->'link')-'title'::text,jsonb_build_object('kind','company_board_card',
    'companyId',current_setting('w.company')::uuid,
    'boardId',(select id from atum_private.company_boards where company=current_setting('w.company')::uuid),
    'cardId',pg_temp.card_id(),'url',pg_temp.board_url()||'/card/'||pg_temp.card_id()::text),
  'the fresh claim links this company''s seeded getting-started card');
select is((select array_agg(k order by k)::text from jsonb_object_keys(current_setting('w.claim')::jsonb) k),
  '{agentPill,claimed,executorId,intentId,link,locale,membershipIncarnation,mention,requestId,resource,schemaVersion,text,transactionId}',
  'the claim answer carries exactly the frozen keys (no device, no private signal)');
select is(pg_temp.row_state(),'publishing/0/-/'||(select device from atum_private.company_private_cos_identity_jobs
    where membership_incarnation=current_setting('w.incarnation')::uuid),
  'first issue records the publishing device from the server''s own identity-job row');
select is(pg_temp.claim(current_setting('w.request')::uuid)::text,current_setting('w.claim'),
  'a repeated claim re-issues the same intent and transaction while the greeting is unpublished');
select is((select count(*)::text from atum_private.company_private_cos_controller_receipts
  where request=current_setting('w.request')::uuid and resource='greeting'),'1',
  'the claim keeps exactly one receipt for its request ID');

-- Conflicting reuse keeps its fingerprint: (requestId, executor, input).
select throws_ok(format('select atum.company_private_cos_greeting_claim(%L,%L,%L,%L)',current_setting('w.controller'),
  repeat('7',64),current_setting('w.executor'),jsonb_build_object('schemaVersion',1,
    'requestId',current_setting('w.request')::uuid,'membershipIncarnation',gen_random_uuid())),
  'PT409','matrix_request_conflict','the claim request ID cannot be reused with a different input');
savepoint other_executor;
update atum_private.company_private_cos_controller_receipts set executor=gen_random_uuid()
  where request=current_setting('w.request')::uuid;
select throws_ok(format('select pg_temp.claim(%L)',current_setting('w.request')),
  'PT409','matrix_request_conflict','the claim request ID cannot be reused by a different executor');
rollback to other_executor;
select throws_ok(format('select atum.company_private_cos_greeting_claim(%L,%L,%L,%L)',current_setting('w.controller'),
  repeat('8',64),current_setting('w.executor'),pg_temp.claim_input(gen_random_uuid())),
  'P0001','matrix_invalid','a claim without the controller credential is refused');
-- A receipt that is not this claim's own (here another resource under the same request ID,
-- executor and input) is refused and kept byte for byte. The concurrent interleaving is
-- scripts/test-private-cos-greeting-claim-race.py.
savepoint foreign_receipt;
update atum_private.company_private_cos_controller_receipts set resource='ready',result='{"kept":true}'
  where request=current_setting('w.request')::uuid;
select throws_ok(format('select pg_temp.claim(%L)',current_setting('w.request')),
  'PT409','matrix_request_conflict','a receipt of another resource under the claim''s request ID conflicts');
select is((select resource||' '||result::text from atum_private.company_private_cos_controller_receipts
  where request=current_setting('w.request')::uuid),'ready {"kept": true}',
  'a conflicting receipt is never deleted or replaced by a claim');
rollback to foreign_receipt;

-- Device mismatch: not claimed, signalled, nothing changed.
savepoint device_mismatch;
select set_config('w.before',pg_temp.row_state(),true);
update atum_private.company_private_cos_identity_jobs set device='PRIVATE_COS_W0625_OTHER_DEVICE'
  where membership_incarnation=current_setting('w.incarnation')::uuid;
select is(pg_temp.claim(current_setting('w.request')::uuid),jsonb_build_object('schemaVersion',1,
    'requestId',current_setting('w.request')::uuid,'executorId',current_setting('w.executor')::uuid,
    'resource','greeting','claimed',false,'membershipIncarnation',current_setting('w.incarnation')::uuid,
    '_deviceMismatch',true),
  'an intent issued to another device is not re-issued and the mismatch is signalled');
select is(pg_temp.row_state(),current_setting('w.before'),'a device mismatch changes no greeting state');
select throws_ok(format('select atum.company_private_cos_greeting_claim(%L,%L,%L,%L)',current_setting('w.controller'),
  repeat('7',64),current_setting('w.executor'),jsonb_build_object('schemaVersion',1,
    'requestId',current_setting('w.request')::uuid,'membershipIncarnation',gen_random_uuid())),
  'PT409','matrix_request_conflict','a device mismatch does not weaken conflict detection');
rollback to device_mismatch;

-- An acknowledgement is recorded only for this pair's welcome.
select set_config('w.before',pg_temp.row_state(),true);
create temp table w_refused(label text,event text,facts jsonb) on commit drop;
insert into w_refused values
  ('an ordinary reply from the bound agent','$w0625-reply',jsonb_build_object('schemaVersion',1,
    'roomId','!w0625-private:matrix.invalid','eventId','$w0625-reply',
    'senderUserId','@w0625-private-cos:matrix.invalid','eventType','m.room.message','messageType','m.text',
    'body','Here is the answer to your question.','redacted',false)),
  ('a welcome linking another company''s board','$w0625-other-board',pg_temp.welcome(current_setting('w.claim')::jsonb,
    '$w0625-other-board',jsonb_build_object('body',(current_setting('w.claim')::jsonb->>'text')||E'\n\n'
      ||'Open company board: https://atumplatform.com/#atum-board/'||gen_random_uuid()||'/'||gen_random_uuid()))),
  ('a welcome linking an unknown card of this board','$w0625-other-card',pg_temp.welcome(current_setting('w.claim')::jsonb,
    '$w0625-other-card',jsonb_build_object('body',(current_setting('w.claim')::jsonb->>'text')||E'\n\n'
      ||'Getting started: '||pg_temp.board_url()||'/card/'||gen_random_uuid()))),
  ('a welcome sent by the member','$w0625-member',pg_temp.welcome(current_setting('w.claim')::jsonb,'$w0625-member',
    jsonb_build_object('senderUserId','@w0625_member:matrix.invalid'))),
  ('a welcome in another room','$w0625-room',pg_temp.welcome(current_setting('w.claim')::jsonb,'$w0625-room',
    jsonb_build_object('roomId','!w0625-elsewhere:matrix.invalid'))),
  ('a redacted welcome','$w0625-redacted',pg_temp.welcome(current_setting('w.claim')::jsonb,'$w0625-redacted',
    jsonb_build_object('redacted',true))),
  ('a welcome mentioning anyone else as well','$w0625-mentions',pg_temp.welcome(current_setting('w.claim')::jsonb,
    '$w0625-mentions',jsonb_build_object('mentionedUserIds',
      jsonb_build_array('@w0625_member:matrix.invalid','@w0625-private-cos:matrix.invalid')))),
  ('a welcome without the agent pill','$w0625-pill',pg_temp.welcome(current_setting('w.claim')::jsonb,'$w0625-pill',
    jsonb_build_object('formattedBody',current_setting('w.claim')::jsonb->>'text'))),
  ('a welcome with other text','$w0625-text',pg_temp.welcome(current_setting('w.claim')::jsonb,'$w0625-text',
    jsonb_build_object('body','Welcome back!'||E'\n\n'||'Open company board: '||pg_temp.board_url()))),
  ('a notice instead of a text message','$w0625-notice',pg_temp.welcome(current_setting('w.claim')::jsonb,'$w0625-notice',
    jsonb_build_object('messageType','m.notice'))),
  ('facts read for a different event','$w0625-named',pg_temp.welcome(current_setting('w.claim')::jsonb,'$w0625-read')),
  ('an event the Shell could not find','$w0625-absent',null);
select throws_ok(format('select pg_temp.ack(%L,%L)',event,facts),'P0001','matrix_denied',label||' is not a welcome')
  from w_refused order by label;
select is(pg_temp.row_state(),current_setting('w.before'),'a refused acknowledgement leaves the greeting row unchanged');
select is((select count(*)::text from atum_private.company_private_cos_controller_receipts
  where request=current_setting('w.ack')::uuid),'0','a refused acknowledgement records no receipt');
select is(pg_temp.claim(current_setting('w.request')::uuid)::text,current_setting('w.claim'),
  'after a refused acknowledgement the greeting is still claimable with the same intent');

-- Every emitted form is a welcome. Each case claims for real, then acknowledges what the host sends.
-- Vietnamese pair, getting-started card present.
savepoint vi_card_form;
update atum_private.company_private_cos_pairs set locale='vi'
  where membership_incarnation=current_setting('w.incarnation')::uuid;
select set_config('w.form',pg_temp.claim(current_setting('w.request')::uuid)::text,true);
select ok(current_setting('w.form')::jsonb->>'text'=
      'Chào mừng bạn! Tôi là Chief of Staff riêng của bạn—hãy hỏi @Chief of Staff tại đây hoặc mở bảng công ty.'
    and current_setting('w.form')::jsonb->>'locale'='vi'
    and current_setting('w.form')::jsonb#>>'{link,url}'=pg_temp.board_url()||'/card/'||pg_temp.card_id()::text
    and current_setting('w.form')::jsonb->>'intentId'=current_setting('w.claim')::jsonb->>'intentId',
  'a Vietnamese pair is issued the Vietnamese welcome for the same intent and card');
select is(pg_temp.ack('$w0625-vi',pg_temp.welcome(current_setting('w.form')::jsonb,'$w0625-vi'))
  ->>'publishedEventId','$w0625-vi','the Vietnamese welcome with this company''s getting-started card is accepted');
rollback to vi_card_form;
-- Board-only fallback: without a live getting-started card the claim links the board itself.
savepoint board_form;
update atum_private.company_board_cards set archived=true
  where company=current_setting('w.company')::uuid and id=pg_temp.card_id();
select set_config('w.form',pg_temp.claim(current_setting('w.request')::uuid)::text,true);
select is(current_setting('w.form')::jsonb->'link',jsonb_build_object('kind','company_board',
    'companyId',current_setting('w.company')::uuid,
    'boardId',(select id from atum_private.company_boards where company=current_setting('w.company')::uuid),
    'title','Open company board','url',pg_temp.board_url()),
  'with the card archived the claim falls back to the board link');
select is(pg_temp.ack('$w0625-board',pg_temp.welcome(current_setting('w.form')::jsonb,'$w0625-board'))
  ->>'publishedEventId','$w0625-board','the board-only welcome is accepted');
rollback to board_form;
-- A board-only welcome sent before the card existed is still this pair's welcome.
savepoint earlier_board_form;
select is(pg_temp.ack('$w0625-earlier',pg_temp.welcome(current_setting('w.claim')::jsonb,'$w0625-earlier',
    jsonb_build_object('body',(current_setting('w.claim')::jsonb->>'text')||E'\n\n'
      ||'Open company board: '||pg_temp.board_url())))
  ->>'publishedEventId','$w0625-earlier','a board-only welcome is accepted while the card exists');
rollback to earlier_board_form;

-- The real welcome is recorded once.
select is(pg_temp.ack('$w0625-welcome',pg_temp.welcome(current_setting('w.claim')::jsonb,'$w0625-welcome')),
  jsonb_build_object('schemaVersion',1,'requestId',current_setting('w.ack')::uuid,
    'executorId',current_setting('w.executor')::uuid,'resource','published','accepted',true,
    'intentId',(current_setting('w.claim')::jsonb->>'intentId')::uuid,'publishedEventId','$w0625-welcome'),
  'the verified welcome is acknowledged in the frozen shape');
select ok(pg_temp.row_state() like 'published/1/$w0625-welcome/%'
  and (select greeting_state from atum_private.company_private_cos_pairs
    where membership_incarnation=current_setting('w.incarnation')::uuid)='published',
  'the greeting records exactly one publication');

-- Late acknowledgement: the same event is idempotent and needs no evidence; another event conflicts.
select set_config('w.before',pg_temp.row_state(),true);
select is(pg_temp.ack('$w0625-welcome',null)->>'publishedEventId','$w0625-welcome',
  'a late acknowledgement of the recorded event is idempotent');
select throws_ok(format('select pg_temp.ack(%L,%L)','$w0625-second',
    pg_temp.welcome(current_setting('w.claim')::jsonb,'$w0625-second')),
  'PT409','matrix_request_conflict','a late acknowledgement naming another event conflicts');
select is(pg_temp.row_state(),current_setting('w.before'),'a conflicting acknowledgement changes nothing');

-- The populated stale receipt: the legacy path still replays claimed:true; the repair never does.
select is((select result->>'claimed' from atum_private.company_private_cos_controller_receipts
  where request=current_setting('w.request')::uuid),'true',
  'the stored claim receipt of a published greeting still says claimed');
select is(pg_temp.legacy_claim(current_setting('w.request')::uuid)::text,current_setting('w.claim'),
  'other callers keep legacy replay semantics: the untouched controller returns its stored receipt');
select is(pg_temp.claim(current_setting('w.request')::uuid),jsonb_build_object('schemaVersion',1,
    'requestId',current_setting('w.request')::uuid,'executorId',current_setting('w.executor')::uuid,
    'resource','greeting','claimed',false,'membershipIncarnation',current_setting('w.incarnation')::uuid),
  'a published greeting is not claimed, whatever receipt is stored for the request');
select is(pg_temp.claim(gen_random_uuid())->>'claimed','false','a published greeting is not claimed under a new request ID');
select is(pg_temp.row_state(),current_setting('w.before'),'claims against a published greeting change nothing');
select throws_ok(format('select atum.company_private_cos_greeting_claim(%L,%L,%L,%L)',current_setting('w.controller'),
  repeat('7',64),current_setting('w.executor'),jsonb_build_object('schemaVersion',1,
    'requestId',current_setting('w.request')::uuid,'membershipIncarnation',gen_random_uuid())),
  'PT409','matrix_request_conflict','conflict detection survives the receipt refresh');

select * from finish();
rollback;
