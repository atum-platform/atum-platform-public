begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

-- Generic Start chat is a service-only insert-if-absent authority. The Shell
-- verifies candidate room membership in Synapse before it invokes this RPC.
select ok((select relrowsecurity from pg_class
  where oid='atum_private.app_bot_start_requests'::regclass),
  'Start request replay state has row level security');
select ok((select relrowsecurity from pg_class
  where oid='atum_private.canonical_room_replacements'::regclass),
  'canonical replacement records have row level security');
select ok(not has_table_privilege(role_name,'atum_private.app_bot_start_requests',
    'SELECT,INSERT,UPDATE,DELETE'),role_name||' has no direct Start request access')
from unnest(array['public','anon','authenticated','service_role','ledger_service','atum_drive_ingress']) role_name;
select ok(not has_table_privilege(role_name,'atum_private.canonical_room_replacements',
    'SELECT,INSERT,UPDATE,DELETE'),role_name||' has no direct replacement-record access')
from unnest(array['public','anon','authenticated','service_role','ledger_service','atum_drive_ingress']) role_name;
select ok(has_function_privilege('service_role','atum.app_bot_start(uuid,text,uuid,text,text)','EXECUTE')
  and not has_function_privilege('anon','atum.app_bot_start(uuid,text,uuid,text,text)','EXECUTE')
  and not has_function_privilege('authenticated','atum.app_bot_start(uuid,text,uuid,text,text)','EXECUTE')
  and not has_function_privilege('public','atum.app_bot_start(uuid,text,uuid,text,text)','EXECUTE'),
  'only service_role may arbitrate a Start request');
select ok(has_function_privilege('service_role','atum.prune_app_bot_start_requests(interval,integer)','EXECUTE')
  and not has_function_privilege('authenticated','atum.prune_app_bot_start_requests(interval,integer)','EXECUTE')
  and not has_function_privilege('service_role','atum_private.app_bot_start_availability(uuid,text)','EXECUTE'),
  'retention is service-only while the availability helper stays private');
select ok((select prosecdef and proconfig='{"search_path=pg_catalog, pg_temp"}'
  from pg_proc where oid='atum.app_bot_start(uuid,text,uuid,text,text)'::regprocedure),
  'the Start RPC is a search-path-pinned security definer');

-- A fourth, fixture-only app proves the RPC resolves the database catalog and
-- never a Moon/Andy/Skinexa slug list.
insert into atum.principals(id,kind,state) values
  ('28700000-0000-4000-8000-000000000001','human','active'),
  ('28700000-0000-4000-8000-000000000002','human','active'),
  ('28700000-0000-4000-8000-00000000b001','app','active');
insert into atum.apps(id,slug,display_name,verification_tier,status,disabled_at,disabled_reason)
values('28700000-0000-4000-8000-000000000010','acme','Acme','verified','disabled',
  clock_timestamp(),'tap fixture registration');
insert into atum.app_versions(
  id,app_id,version,runtime_kind,protocol_version,config_digest,status,
  conformance_status,conformance_evidence_digest,conformance_checked_at,approved_at
) values(
  '28700000-0000-4000-8000-000000000011','28700000-0000-4000-8000-000000000010',
  '287.synthetic','internal',2,repeat('1',64),'approved','passed',repeat('2',64),
  clock_timestamp(),clock_timestamp()
);
update atum.apps set active_version_id='28700000-0000-4000-8000-000000000011',
  status='active',disabled_at=null,disabled_reason=null
where id='28700000-0000-4000-8000-000000000010';
insert into atum_private.app_bots(
  app_id,slug,principal,issuer,mas_user,matrix_user,handle,display_name,avatar_path,
  avatar_sha256,direct_profile,group_profile,groups_enabled,guest_enabled,
  disclosure_version,open_route,purchase_route,state,lease_holder,lease_expires_at
) values(
  '28700000-0000-4000-8000-000000000010','acme','28700000-0000-4000-8000-00000000b001',
  'https://mas.test','ACMEBOT','@app-acme:atumplatform.com','acme_bot','Acme',
  '/specialists/acme.png',repeat('a',64),'atum.turn-memory/1','atum.turn-room/1',
  false,false,1,'chat','chat','active','28700000-0000-4000-8000-000000000099',
  clock_timestamp()+interval '5 minutes'
);
insert into atum_private.app_bot_devices(
  app_id,generation,device_id,ed25519,curve25519,published_at
) values(
  '28700000-0000-4000-8000-000000000010',1,'ATUM_APP_BOT_ACME_1',
  repeat('A',43),repeat('B',43),clock_timestamp()
);

-- The verified second phase rechecks live bot availability. A temporary pause
-- returns unavailable and writes no room; recovery lets the same pending
-- request finish because its candidate was never committed.
select is(atum.app_bot_start(
  '28700000-0000-4000-8000-000000000001','acme',
  '28700000-0000-4000-8000-000000000100',null
)->>'state','create','availability fixture starts pending');
update atum_private.app_bots set state='paused'
where app_id='28700000-0000-4000-8000-000000000010';
select is(atum.app_bot_start(
  '28700000-0000-4000-8000-000000000001','acme',
  '28700000-0000-4000-8000-000000000100','!paused:atum.test'
),jsonb_build_object('state','unavailable','reason','bot_unavailable'),
  'candidate commit rechecks and refuses a newly paused bot');
select is((select count(*)::integer from atum_private.canonical_rooms
  where owner='28700000-0000-4000-8000-000000000001'
    and app_id='28700000-0000-4000-8000-000000000010'),0,
  'failed availability recheck records no canonical room');
update atum_private.app_bots set state='active'
where app_id='28700000-0000-4000-8000-000000000010';
select is(atum.app_bot_start(
  '28700000-0000-4000-8000-000000000001','acme',
  '28700000-0000-4000-8000-000000000100','!paused:atum.test'
)->>'roomId','!paused:atum.test','the same pending request can finish after recovery');
delete from atum_private.app_bot_start_requests
where owner='28700000-0000-4000-8000-000000000001'
  and request_id='28700000-0000-4000-8000-000000000100';
delete from atum_private.canonical_rooms
where owner='28700000-0000-4000-8000-000000000001'
  and app_id='28700000-0000-4000-8000-000000000010';

select is(atum.app_bot_start(
  '28700000-0000-4000-8000-000000000001','acme',
  '28700000-0000-4000-8000-000000000101',null
),jsonb_build_object('state','create','botUserId','@app-acme:atumplatform.com'),
  'an unknown-to-source catalog slug returns the generic create wire');
select is(atum.app_bot_start(
  '28700000-0000-4000-8000-000000000001','acme',
  '28700000-0000-4000-8000-000000000101',null
),jsonb_build_object('state','create','botUserId','@app-acme:atumplatform.com'),
  'a pending request replays without a write or duplicate');

select is(atum.app_bot_start(
  '28700000-0000-4000-8000-000000000001','acme',
  '28700000-0000-4000-8000-000000000101','!adopted:atum.test'
),jsonb_build_object('state','ready','roomId','!adopted:atum.test',
    'botUserId','@app-acme:atumplatform.com'),
  'a verified existing DM is adopted as canonical');
select is((select count(*)::integer from atum_private.canonical_rooms
  where owner='28700000-0000-4000-8000-000000000001'
    and app_id='28700000-0000-4000-8000-000000000010'),1,
  'insert-if-absent records exactly one owner and app row');
select is(atum.app_bot_start(
  '28700000-0000-4000-8000-000000000001','acme',
  '28700000-0000-4000-8000-000000000101','!adopted:atum.test'
),jsonb_build_object('state','ready','roomId','!adopted:atum.test',
    'botUserId','@app-acme:atumplatform.com'),
  'a terminal request replays the exact winning room');
select throws_ok($$select atum.app_bot_start(
  '28700000-0000-4000-8000-000000000001','acme',
  '28700000-0000-4000-8000-000000000101','!changed:atum.test')$$,
  'PT409','app_bot_start_request_conflict',
  'one request UUID cannot name a second candidate');
select is(atum.app_bot_start(
  '28700000-0000-4000-8000-000000000001','acme',
  '28700000-0000-4000-8000-000000000102',null
),jsonb_build_object('state','ready','roomId','!adopted:atum.test',
    'botUserId','@app-acme:atumplatform.com'),
  'a fresh request opens the existing canonical room');

-- A client may replace a dead canonical room only after the Shell has proved
-- the old room invalid and the candidate valid. SQL compare-and-swaps the exact
-- old value and writes a private replacement record.
select is(atum.app_bot_start(
  '28700000-0000-4000-8000-000000000001','acme',
  '28700000-0000-4000-8000-000000000105',null
)->>'roomId','!adopted:atum.test','repair request first observes the old canonical room');

-- Replacement is a narrow compare-and-swap, not a second insert path. Each
-- guard below fails before SQL can alter the canonical mapping.
select throws_ok($$select atum.app_bot_start(
  '28700000-0000-4000-8000-000000000001','acme',
  '28700000-0000-4000-8000-000000000105','!adopted:atum.test','!adopted:atum.test')$$,
  '22023','app_bot_invalid','a replacement candidate must differ from the room it replaces');
select is(atum.app_bot_start(
  '28700000-0000-4000-8000-000000000002','acme',
  '28700000-0000-4000-8000-000000000206',null
)->>'state','create','replacement guard fixture has a non-ready request');
select throws_ok($$select atum.app_bot_start(
  '28700000-0000-4000-8000-000000000002','acme',
  '28700000-0000-4000-8000-000000000206','!candidate:atum.test','!adopted:atum.test')$$,
  'PT409','app_bot_start_request_conflict','a non-ready request cannot replace a canonical room');
select is(atum.app_bot_start(
  '28700000-0000-4000-8000-000000000001','acme',
  '28700000-0000-4000-8000-000000000108',null
)->>'roomId','!adopted:atum.test','resolved-room mismatch fixture observes the canonical room');
select throws_ok($$select atum.app_bot_start(
  '28700000-0000-4000-8000-000000000001','acme',
  '28700000-0000-4000-8000-000000000108','!candidate:atum.test','!different:atum.test')$$,
  'PT409','app_bot_start_request_conflict','replacement must name the request resolved room');

select is(atum.app_bot_start(
  '28700000-0000-4000-8000-000000000001','acme',
  '28700000-0000-4000-8000-000000000107',null
)->>'roomId','!adopted:atum.test','stale compare-and-swap fixture observes the old room');
update atum_private.canonical_rooms set room_id='!concurrent:atum.test'
where owner='28700000-0000-4000-8000-000000000001'
  and app_id='28700000-0000-4000-8000-000000000010';
select is(atum.app_bot_start(
  '28700000-0000-4000-8000-000000000001','acme',
  '28700000-0000-4000-8000-000000000107','!stale-candidate:atum.test','!adopted:atum.test'
),jsonb_build_object('state','ready','roomId','!concurrent:atum.test',
    'botUserId','@app-acme:atumplatform.com'),
  'a stale compare-and-swap returns the concurrent canonical winner');
select is((select count(*)::integer from atum_private.canonical_room_replacements
  where request_id='28700000-0000-4000-8000-000000000107'),0,
  'a stale compare-and-swap records no replacement');
update atum_private.canonical_rooms set room_id='!adopted:atum.test'
where owner='28700000-0000-4000-8000-000000000001'
  and app_id='28700000-0000-4000-8000-000000000010';

select is(atum.app_bot_start(
  '28700000-0000-4000-8000-000000000001','acme',
  '28700000-0000-4000-8000-000000000105','!replacement:atum.test','!adopted:atum.test'
),jsonb_build_object('state','ready','roomId','!replacement:atum.test',
    'botUserId','@app-acme:atumplatform.com'),
  'verified repair atomically replaces the exact dead canonical room');
select is((select room_id from atum_private.canonical_rooms
  where owner='28700000-0000-4000-8000-000000000001'
    and app_id='28700000-0000-4000-8000-000000000010'),
  '!replacement:atum.test','canonical lookup now names the replacement');
select is((select count(*)::integer from atum_private.canonical_room_replacements
  where owner='28700000-0000-4000-8000-000000000001'
    and app_id='28700000-0000-4000-8000-000000000010'),1,
  'repair retains one private replacement record');
select is((select prior_room_id from atum_private.canonical_room_replacements
  where owner='28700000-0000-4000-8000-000000000001'
    and app_id='28700000-0000-4000-8000-000000000010'),
  '!adopted:atum.test','replacement record freezes the prior room');
select is((select replacement_room_id from atum_private.canonical_room_replacements
  where owner='28700000-0000-4000-8000-000000000001'
    and app_id='28700000-0000-4000-8000-000000000010'),
  '!replacement:atum.test','replacement record freezes the new room');
select throws_ok($$select atum.app_bot_start(
  '28700000-0000-4000-8000-000000000001','acme',
  '28700000-0000-4000-8000-000000000105','!other:atum.test','!adopted:atum.test')$$,
  'PT409','app_bot_start_request_conflict','a repair request cannot switch candidates');

update atum_private.app_bot_start_requests set updated_at=clock_timestamp()-interval '31 days'
where owner='28700000-0000-4000-8000-000000000001'
  and request_id='28700000-0000-4000-8000-000000000105';
select is(atum.prune_app_bot_start_requests(interval '30 days',1),1,
  'bounded retention prunes a Start request older than 30 days');
select is((select count(*)::integer from atum_private.canonical_room_replacements
  where request_id='28700000-0000-4000-8000-000000000105'),0,
  'pruning the request cascades its replacement evidence');
select throws_ok($$select atum.prune_app_bot_start_requests(interval '1 hour',500)$$,
  '22023','app_bot_invalid','retention cannot be shortened below one day');

-- Two devices see create, then submit different verified candidates. The
-- unique canonical index selects one winner; the loser receives that winner.
delete from atum_private.app_bot_start_requests
where owner='28700000-0000-4000-8000-000000000001';
delete from atum_private.canonical_rooms
where owner='28700000-0000-4000-8000-000000000001'
  and app_id='28700000-0000-4000-8000-000000000010';
select is(atum.app_bot_start(
  '28700000-0000-4000-8000-000000000001','acme',
  '28700000-0000-4000-8000-000000000103',null
)->>'state','create','race participant A is told to create');
select is(atum.app_bot_start(
  '28700000-0000-4000-8000-000000000001','acme',
  '28700000-0000-4000-8000-000000000104',null
)->>'state','create','race participant B is told to create');
select is(atum.app_bot_start(
  '28700000-0000-4000-8000-000000000001','acme',
  '28700000-0000-4000-8000-000000000103','!winner:atum.test'
)->>'roomId','!winner:atum.test','the first verified candidate wins');
select is(atum.app_bot_start(
  '28700000-0000-4000-8000-000000000001','acme',
  '28700000-0000-4000-8000-000000000104','!loser:atum.test'
),jsonb_build_object('state','ready','roomId','!winner:atum.test',
    'botUserId','@app-acme:atumplatform.com'),
  'the losing client receives the canonical winner');
select is((select count(*)::integer from atum_private.canonical_rooms
  where owner='28700000-0000-4000-8000-000000000001'
    and app_id='28700000-0000-4000-8000-000000000010'),1,
  'the race leaves one canonical row');
select is((select candidate_room_id from atum_private.app_bot_start_requests
  where owner='28700000-0000-4000-8000-000000000001'
    and request_id='28700000-0000-4000-8000-000000000104'),
  '!loser:atum.test','the losing candidate is retained only as private replay evidence');
select is((select resolved_room_id from atum_private.app_bot_start_requests
  where owner='28700000-0000-4000-8000-000000000001'
    and request_id='28700000-0000-4000-8000-000000000104'),
  '!winner:atum.test','the losing request is terminal on the winner');

-- Closed refusal reasons are successful, idempotent envelopes. They perform no
-- canonical write and reveal no app, bot, installation or subject identifier.
select is(atum.app_bot_start(
  '28700000-0000-4000-8000-000000000002','does-not-exist',
  '28700000-0000-4000-8000-000000000201',null
),jsonb_build_object('state','unavailable','reason','not_published'),
  'an unpublished slug returns the closed not_published reason');

update atum.apps set status='disabled',disabled_at=clock_timestamp(),disabled_reason='tap'
where id='28700000-0000-4000-8000-000000000010';
select is(atum.app_bot_start(
  '28700000-0000-4000-8000-000000000002','acme',
  '28700000-0000-4000-8000-000000000202',null
),jsonb_build_object('state','unavailable','reason','app_unavailable'),
  'a disabled app returns the closed app_unavailable reason');
update atum.apps set status='active',disabled_at=null,disabled_reason=null
where id='28700000-0000-4000-8000-000000000010';
select is(atum.app_bot_start(
  '28700000-0000-4000-8000-000000000002','acme',
  '28700000-0000-4000-8000-000000000202',null
),jsonb_build_object('state','unavailable','reason','app_unavailable'),
  'an unavailable request replays its frozen reason after recovery');

update atum_private.app_bots set state='paused'
where app_id='28700000-0000-4000-8000-000000000010';
select is(atum.app_bot_start(
  '28700000-0000-4000-8000-000000000002','acme',
  '28700000-0000-4000-8000-000000000203',null
),jsonb_build_object('state','unavailable','reason','bot_unavailable'),
  'a paused bot returns the closed bot_unavailable reason');
update atum_private.app_bots set state='active'
where app_id='28700000-0000-4000-8000-000000000010';

select throws_ok($$select atum.app_bot_start(
  '28700000-0000-4000-8000-0000000000ff','acme',
  '28700000-0000-4000-8000-000000000204',null)$$,
  '42501','matrix_denied','an inactive or unknown owner is refused');
select throws_ok($$select atum.app_bot_start(
  '28700000-0000-4000-8000-000000000002','acme',
  '28700000-0000-4000-8000-000000000205','room:atum.test')$$,
  '22023','app_bot_invalid','a malformed candidate room is refused');
select throws_ok($$select atum.app_bot_start(
  '28700000-0000-4000-8000-000000000002','moon',
  '28700000-0000-4000-8000-000000000203',null)$$,
  'PT409','app_bot_start_request_conflict','one request UUID cannot move across app slugs');

select is((select count(*)::integer from atum_private.canonical_rooms
  where owner='28700000-0000-4000-8000-000000000002'),0,
  'refusals never write a canonical room');

select * from finish();
rollback;
