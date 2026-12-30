-- 0629: Matrix bot fleet SQL contract (plan docs/plans/plug-and-play-slice2-bot-fleet.md, workstream A).
-- Declared policy columns and backfill, host/public catalog projection, operator enrollment, and the
-- Bot API admission state/acceptance-cohort guard with its shared eligibility predicate.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(116);

\set moon '00000000-0000-4000-8000-000000000002'
\set andy '00000000-0000-4000-8000-000000000003'
\set river '62900000-0000-4000-8000-000000000010'
\set lake '62900000-0000-4000-8000-000000000011'
\set host '62900000-0000-4000-8000-0000000000f1'
\set listed '62900000-0000-4000-8000-000000000001'
\set unlisted '62900000-0000-4000-8000-000000000002'
\set suspended '62900000-0000-4000-8000-000000000003'
\set viewer '62900000-0000-4000-8000-000000000004'

-- A dormant row enrolled outside this migration (as the production Bot API Canary was) takes the defaults.
insert into atum.apps(id,slug,display_name,verification_tier,status)
values('62900000-0000-4000-8000-0000000000c1','fleet-canary','Fleet Canary','unverified','disabled');
insert into atum.principals(id,kind) values('62900000-0000-4000-8000-0000000000c2','app');
insert into atum_private.app_bots(app_id,slug,principal,handle,display_name,avatar_path,avatar_sha256,
  direct_profile,group_profile,disclosure_version,open_route,purchase_route,state)
values('62900000-0000-4000-8000-0000000000c1','fleet_canary','62900000-0000-4000-8000-0000000000c2',
  'fleet_canary_bot','Fleet Canary','/specialists/moon-bot.png',repeat('c',64),
  'atum.turn-memory/1','atum.turn-room/1',1,'chat','chat','paused');
insert into atum_private.app_bot_devices(app_id,generation,device_id)
values('62900000-0000-4000-8000-0000000000c1',1,'ATUM_APP_BOT_FLEET_CANARY_1');

-- 1. Declared columns and backfill -----------------------------------------------------------------
select is((select array_agg(slug order by slug) from atum_private.app_bots where group_member),
  array['moon'],'group_member is true for Moon alone over every enrolled row');
select is((select array_agg(slug order by slug) from atum_private.app_bots where notice_code_set='v1_named'),
  array['andy'],'notice_code_set is v1_named for Andy alone over every enrolled row');
select is((select array_agg(slug order by slug) from atum_private.app_bots where notice_code_set='generic'),
  array['fleet_canary','moon','skinexa'],'every other row, the dormant canary included, is generic');
select ok(not (select group_member from atum_private.app_bots where slug='fleet_canary'),
  'a row written without the new columns defaults to not a group member');
select is((select display_name from atum_private.app_bots where slug='skinexa'),'Skinexa',
  'Skinexa seed name is reconciled');
select is((select display_name from atum_private.app_bots where slug='moon')||'/'||
  (select display_name from atum_private.app_bots where slug='andy'),'Moon/Andy','Moon and Andy names are unchanged');
select throws_ok($$update atum_private.app_bots set notice_code_set='andy' where slug='moon'$$,
  '23514',null,'notice_code_set is a closed set');
select throws_ok($$update atum_private.app_bots set group_member=null where slug='moon'$$,
  '23502',null,'group_member is never null');
select ok(not has_column_privilege(r,'atum_private.app_bots','group_member','SELECT,INSERT,UPDATE')
  and not has_column_privilege(r,'atum_private.app_bots','notice_code_set','SELECT,INSERT,UPDATE'),
  r||' has no privilege on the declared columns') from unnest(array['anon','authenticated','service_role']) r;

-- 2. Host catalog projection ----------------------------------------------------------------------
select ok(atum.app_bot_host_add('tap',:'host',repeat('a',64)),'fixture host credential');
create temporary table host_rows as
  select x from jsonb_array_elements(atum.app_bot_host_bots(:'host',repeat('a',64))->'bots') x;
select ok((select bool_and(jsonb_typeof(x->'group_member')='boolean' and x->>'notice_code_set' in ('generic','v1_named')
  and x?'transport_mode') from host_rows),'every host row carries a boolean group_member, a valid notice_code_set and a transport_mode key');
select ok((select x->'transport_mode'='null'::jsonb and x->'bot_id'='null'::jsonb from host_rows where x->>'slug'='fleet_canary'),
  'an unregistered bot emits transport_mode as JSON null, never omits it');
select is((select x->>'group_member' from host_rows where x->>'slug'='moon'),'true','host catalog projects Moon as a group member');
select is((select x->>'notice_code_set' from host_rows where x->>'slug'='andy'),'v1_named','host catalog projects Andy v1_named');
select is((select count(*)::integer from host_rows where x->>'slug' in ('moon','andy') and x->'user_id'='null'::jsonb),2,
  'host catalog still returns unbound bots');

-- 3. Public catalog: bound bots only, no host-only policy -----------------------------------------
insert into atum.principals(id,kind,state) values(:'viewer','human','active');
select is((select count(*)::integer from jsonb_array_elements(atum.app_bot_catalog(:'viewer')) x
  where x->>'slug' in ('moon','andy','fleet_canary')),0,'unbound bots are absent from the public catalog');
select ok(atum.app_bot_provision('tap','moon','https://tap.example','TAP629MOON'),'Moon binds');
select is((select x->>'user_id' from jsonb_array_elements(atum.app_bot_catalog(:'viewer')) x where x->>'slug'='moon'),
  '@app-moon:atumplatform.com','a bound bot is published with its Matrix user');
select ok((select bool_and(not x?'group_member' and not x?'notice_code_set') from jsonb_array_elements(atum.app_bot_catalog(:'viewer')) x),
  'the public descriptor carries neither declared field');
select is((select array_agg(k order by k) from jsonb_array_elements(atum.app_bot_catalog(:'viewer')) x, jsonb_object_keys(x) k
  where x->>'slug'='moon'),
  array['avatar','consent','device','device_generation','direct_profile','disclosure_version','display_name','groups',
    'guest_enabled','handle','open_route_id','open_shared_memory','purchase_route_id','slug','state','transport_mode','user_id','v'],
  'the public descriptor key set is the 0340 key set');
select is((select x->>'groups' from jsonb_array_elements(atum.app_bot_catalog(:'viewer')) x where x->>'slug'='moon'),'true',
  'the public descriptor still projects stored groups_enabled');

-- 4. Enrollment ---------------------------------------------------------------------------------
insert into atum.apps(id,slug,display_name,verification_tier,status) values
  (:'river','river','River','unverified','disabled'),(:'lake','lake','Lake','unverified','disabled'),
  ('62900000-0000-4000-8000-000000000012','river-two','River Two','unverified','disabled'),
  ('62900000-0000-4000-8000-000000000013','9lives','Nine','unverified','disabled');
-- Bot API registration needs an active app; activation needs an approved, conformance-passed version.
create function pg_temp.activate(p_app uuid) returns void language sql as $$
  insert into atum.app_versions(id,app_id,version,runtime_kind,protocol_version,config_digest,status,conformance_status,
    conformance_evidence_digest,conformance_checked_at,approved_at)
  values(p_app,p_app,'629.synthetic','internal',2,repeat('1',64),'approved','passed',repeat('2',64),clock_timestamp(),clock_timestamp());
  update atum.apps set status='active',active_version_id=p_app where id=p_app $$;
select pg_temp.activate(:'river'); select pg_temp.activate(:'lake');
select ok(has_function_privilege('service_role','atum.app_bot_enroll(text,uuid,text,text,integer,text,boolean)','EXECUTE'),
  'enrollment is an operator (service) function');
select ok(not has_function_privilege(r,'atum.app_bot_enroll(text,uuid,text,text,integer,text,boolean)','EXECUTE'),
  r||' cannot enroll') from unnest(array['public','anon','authenticated']) r;
create temporary table enrolled as
  select atum.app_bot_enroll('tap',:'river','/specialists/river-bot.png',repeat('d',64),1,'chat',false) item;
select is((select item->>'app_id' from enrolled),:'river','enrollment returns the app ID');
select is((select item->>'handle' from enrolled),'river_bot','the handle is derived from the app slug');
select is((select item->>'device_id' from enrolled),'ATUM_APP_BOT_RIVER_1','the first device is server-named');
select ok((select item->>'principal' from enrolled) ~ '^[0-9a-f-]{36}$','a new app principal is returned');
select is((select kind from atum.principals where id=(select (item->>'principal')::uuid from enrolled)),'app','the principal is an app principal');
select is((select row(slug,display_name,state,groups_enabled,group_member,notice_code_set,guest_enabled,direct_profile,
    group_profile,open_route,purchase_route,disclosure_version,device_generation,matrix_user,retrieval_enabled)::text
  from atum_private.app_bots where app_id=:'river'),
  '(river,River,provisioning,f,f,generic,f,atum.turn-memory/1,atum.turn-room/1,chat,chat,1,1,,f)',
  'enrollment stores a provisioning, direct-only, generic, unbound row named by the app');
select is((select count(*)::integer from atum_private.app_bot_devices where app_id=:'river' and generation=1
  and device_id='ATUM_APP_BOT_RIVER_1' and published_at is null),1,'the first device is unpublished');
select is(atum.app_bot_enroll('tap',:'river','/specialists/river-bot.png',repeat('d',64),1,'chat',false),
  (select item from enrolled),'an identical retry returns the original IDs');
select is((select count(*)::integer from atum_private.app_bots where slug='river'),1,'an identical retry writes nothing');
select throws_ok(format('select atum.app_bot_enroll(%L,%L,%L,%L,1,%L,false)','tap',:'river','/specialists/river-bot.png',repeat('e',64),'chat'),
  'PT409','app_bot_enroll_conflict','a retry with different inputs conflicts');
select throws_ok(format('select atum.app_bot_enroll(%L,%L,%L,%L,1,%L,true)','tap',:'river','/specialists/river-bot.png',repeat('d',64),'chat'),
  'PT409','app_bot_enroll_conflict','a retry with a different guest flag conflicts');
select throws_ok(format('select atum.app_bot_enroll(%L,%L,%L,%L,1,%L,false)','tap',:'moon','/specialists/moon-bot.png',repeat('d',64),'chat'),
  'PT409','app_bot_enroll_conflict','enrollment never runs over an existing bot');
select throws_ok(format('select atum.app_bot_enroll(%L,%L,%L,%L,1,%L,false)','tap','62900000-0000-4000-8000-000000000012','/specialists/x.png',repeat('d',64),'chat'),
  '22023','app_bot_invalid','a hyphenated slug is refused');
select throws_ok(format('select atum.app_bot_enroll(%L,%L,%L,%L,1,%L,false)','tap','62900000-0000-4000-8000-000000000013','/specialists/x.png',repeat('d',64),'chat'),
  '22023','app_bot_invalid','a slug that cannot form a bot handle is refused');
select throws_ok($$insert into atum.apps(slug,display_name,verification_tier) values('r','R','unverified')$$,
  '23514',null,'a one-character slug cannot exist upstream of enrollment');
select is((select count(*)::integer from atum_private.app_bots where app_id in
  ('62900000-0000-4000-8000-000000000012','62900000-0000-4000-8000-000000000013')),0,'refused slugs write no row');
select throws_ok(format('select atum.app_bot_enroll(%L,%L,%L,%L,1,%L,false)','tap',gen_random_uuid(),'/specialists/x.png',repeat('d',64),'chat'),
  '22023','app_bot_unknown','an unknown app is refused');
select throws_ok(format('select atum.app_bot_enroll(%L,%L,%L,%L,1,%L,false)','tap',:'lake',v,repeat('d',64),'chat'),
  '22023','app_bot_invalid','avatar path '||v||' is refused')
  from unnest(array['/specialists/../secret.png','https://evil.example/a.png','specialists/a.png','//evil.example/a.png']) v;
select throws_ok(format('select atum.app_bot_enroll(%L,%L,%L,%L,%s,%L,false)','tap',:'lake','/specialists/lake.png',sha,dv,route),
  '22023','app_bot_invalid','configuration '||sha||'/'||dv||'/'||route||' is refused')
  from (values ('nothex',1,'chat'),(repeat('d',64),0,'chat'),(repeat('d',64),1,'elsewhere')) v(sha,dv,route);
select throws_ok(format('select atum.app_bot_enroll(null,%L,%L,%L,1,%L,false)',:'lake','/specialists/lake.png',repeat('d',64),'chat'),
  '22023','app_bot_invalid','an operator name is required');
select is(atum.app_bot_enroll('tap',:'lake','/specialists/lake.png',repeat('d',64),2,'top-up',true)->>'handle','lake_bot',
  'a guest bot enrolls');
select is((select direct_profile||'/'||guest_enabled::text||'/'||group_member::text||'/'||notice_code_set from atum_private.app_bots
  where app_id=:'lake'),
  'atum.turn-memory/2/true/false/generic','a guest enrollment takes the guest profile and stays direct-only and generic');

-- Between enrollment and binding: host catalog yes, public catalog no.
select is((select x->>'group_member'||'/'||(x->>'notice_code_set')||'/'||coalesce(x->>'transport_mode','null')
  from jsonb_array_elements(atum.app_bot_host_bots(:'host',repeat('a',64))->'bots') x where x->>'slug'='river'),
  'false/generic/null','an enrolled bot is in the host catalog with the declared defaults');
select is((select count(*)::integer from jsonb_array_elements(atum.app_bot_catalog(:'viewer')) x where x->>'slug'='river'),0,
  'an enrolled, unbound bot is absent from the public catalog');
-- A provisioning refusal leaves it unbound and still absent.
insert into atum.principals(id,kind,state) values(:'listed','human','active'),(:'unlisted','human','active'),(:'suspended','human','suspended');
insert into atum.principal_identities(issuer,subject,principal) values
  ('https://tap.example','TAP629TAKEN',:'viewer'),('https://tap.example','TAP629LISTED',:'listed'),
  ('https://tap.example','TAP629UNLISTED',:'unlisted'),('https://tap.example','TAP629SUSPENDED',:'suspended');
select throws_ok(format('select atum.app_bot_provision(%L,%L,%L,%L)','tap','river','https://tap.example','TAP629TAKEN'),
  'PT409','app_bot_identity_conflict','provisioning onto a taken identity is refused');
select is((select count(*)::integer from jsonb_array_elements(atum.app_bot_catalog(:'viewer')) x where x->>'slug'='river'),0,
  'after a provisioning refusal the bot is still absent');
select ok(atum.app_bot_provision('tap','river','https://tap.example','TAP629RIVER'),'river binds');
select is((select x->>'user_id'||'/'||(x->>'state') from jsonb_array_elements(atum.app_bot_catalog(:'viewer')) x where x->>'slug'='river'),
  '@app-river:atumplatform.com/paused','after binding the bot is published, paused');

-- 5. Bot API admission guard -----------------------------------------------------------------------
insert into atum_private.human_matrix_users(principal,issuer,mas_user,matrix_user) values
  (:'listed','https://tap.example','TAP629LISTED','@listed:atum.test'),
  (:'unlisted','https://tap.example','TAP629UNLISTED','@unlisted:atum.test'),
  (:'suspended','https://tap.example','TAP629SUSPENDED','@suspended:atum.test');
select is(atum.bot_api_app_register(:'river')->>'mode','bot_api','river registers on the Bot API');
create function pg_temp.admit(p_app uuid,p_event text,p_kind text,p_sender text) returns jsonb language sql as $$
  select atum.bot_api_ingress_admit(p_app,'client_sync','!room-'||p_sender,p_event,
    case when p_kind='start' then 'start' else 'message' end,'!room-'||p_sender,
    case p_kind
      when 'photo' then jsonb_build_object('sender_principal_ref',p_sender,'timestamp',1792994400,'kind','photo',
        'photo',jsonb_build_array(jsonb_build_object('object_ref','bot-api-ingress/'||p_app||'/'||md5(p_event),
          'sha256',repeat('1',64),'mime','image/jpeg','size',100,'width',10,'height',10)))
      when 'start' then jsonb_build_object('sender_principal_ref',p_sender,'timestamp',1792994400,'kind','start')
      else jsonb_build_object('sender_principal_ref',p_sender,'timestamp',1792994400,'kind','text','text','hello') end) $$;
create function pg_temp.footprint(p_app uuid) returns text language sql as $$
  select concat_ws('/',(select count(*) from atum_private.bot_api_pairwise_ids where app_id=p_app),
    (select count(*) from atum_private.bot_api_chat_sequences where app_id=p_app),
    (select count(*) from atum_private.bot_api_admissions where app_id=p_app),
    (select count(*) from atum_private.bot_api_deliveries where app_id=p_app),
    (select count(*) from atum_private.bot_api_media where app_id=p_app),
    (select count(*) from atum_private.bot_api_outbound where app_id=p_app),
    (select next_update_id from atum_private.bot_api_apps where app_id=p_app)) $$;
create temporary table marks(k text primary key,v text);

-- Paused: every kind refused with bot_disabled and no footprint.
insert into marks values('paused',pg_temp.footprint(:'river'));
select throws_ok(format('select pg_temp.admit(%L,%L,%L,%L)',:'river','paused-'||k,k,'@listed:atum.test'),
  '42501','bot_disabled','a paused bot refuses '||k) from unnest(array['start','text','photo']) k;
select is(pg_temp.footprint(:'river'),(select v from marks where k='paused'),'a paused refusal leaves no pairwise ID, update, admission, delivery, media or outbound row');
select ok(not atum.bot_api_sender_eligible(:'river','@listed:atum.test'),'a paused bot is eligible for nobody');

-- Provisioning (registered before binding): refused the same way.
select is(atum.bot_api_app_register(:'lake')->>'mode','bot_api','lake registers while still provisioning');
select throws_ok(format('select pg_temp.admit(%L,%L,%L,%L)',:'lake','prov-text','text','@listed:atum.test'),
  '42501','bot_disabled','a provisioning bot refuses admission');

-- Acceptance with one named principal.
select ok(atum.app_bot_set_acceptance('tap','river',array[:'listed'::uuid]),'river names one acceptance principal');
select ok(atum.app_bot_set_state('tap','river','acceptance'),'river enters acceptance');
insert into marks values('acceptance',pg_temp.footprint(:'river'));
select throws_ok(format('select pg_temp.admit(%L,%L,%L,%L)',:'river','acc-'||s||'-'||k,k,s),
  '42501','bot_api_sender_not_admitted','acceptance refuses '||k||' from '||s)
  from unnest(array['@unlisted:atum.test','@ghost:atum.test','@suspended:atum.test']) s, unnest(array['start','text','photo']) k;
select is(pg_temp.footprint(:'river'),(select v from marks where k='acceptance'),
  'refused senders leave no pairwise ID, update, admission, delivery, media or outbound row');
select is(pg_temp.admit(:'river','acc-listed-'||k,k,'@listed:atum.test')->>'duplicate','false',
  'the named principal''s '||k||' is admitted') from unnest(array['start','text','photo']) k;
select is((select count(*)::integer from atum_private.bot_api_admissions where app_id=:'river' and public_update is not null),3,
  'the named principal produced three updates');
select is((select count(*)::integer from atum_private.bot_api_deliveries where app_id=:'river'),3,
  'the named principal produced three webhook deliveries');
select ok(atum.bot_api_sender_eligible(:'river','@listed:atum.test'),'eligibility: the named principal is eligible');
select ok(not atum.bot_api_sender_eligible(:'river',s),'eligibility: '||s||' is not eligible')
  from unnest(array['@unlisted:atum.test','@ghost:atum.test','@suspended:atum.test']) s;

-- An existing admission is a duplicate in every state.
select is(pg_temp.admit(:'river','acc-listed-text','text','@listed:atum.test')->>'duplicate','true','acceptance: duplicate replay');
select ok(atum.app_bot_set_state('tap','river','paused'),'river pauses');
select is(pg_temp.admit(:'river','acc-listed-'||k,k,'@listed:atum.test')->>'duplicate','true','paused: '||k||' replay is still a duplicate')
  from unnest(array['start','text','photo']) k;
select ok(atum.app_bot_set_state('tap','river','active'),'river becomes active');
select is(pg_temp.admit(:'river','acc-listed-text','text','@listed:atum.test')->>'duplicate','true','active: duplicate replay');

-- Active: admitted exactly as before, for any sender.
select is(pg_temp.admit(:'river','act-'||s,'text',s)->>'duplicate','false','an active bot admits '||s)
  from unnest(array['@unlisted:atum.test','@ghost:atum.test','person:opaque']) s;
select ok(atum.bot_api_sender_eligible(:'river','@ghost:atum.test'),'eligibility: an active bot is eligible for everyone');

-- The legacy-mode branch is unchanged: it precedes the guard.
select ok(atum.app_bot_set_state('tap','river','paused'),'river pauses again');
select is(atum.bot_api_operator_set_mode(:'river','legacy_turn','0629 legacy branch')->>'mode','legacy_turn','river moves to the legacy transport');
select is(pg_temp.admit(:'river','legacy-paused','text','@ghost:atum.test')->>'mode','legacy_turn',
  'a legacy-mode admission is recorded as before (the guard follows the legacy branch)');

-- Eligibility RPC surface.
select ok(not atum.bot_api_sender_eligible(gen_random_uuid(),'@listed:atum.test'),'eligibility: an unknown app is false');
select throws_ok(format('select atum.bot_api_sender_eligible(%L,%L)',:'river',''),'22023','bot_api_invalid','eligibility: an empty reference is invalid');
select ok(has_function_privilege('service_role','atum.bot_api_sender_eligible(uuid,text)','EXECUTE'),'the eligibility RPC is service-only');
select ok(not has_function_privilege(r,'atum.bot_api_sender_eligible(uuid,text)','EXECUTE'),r||' cannot call the eligibility RPC')
  from unnest(array['public','anon','authenticated']) r;
select ok(not has_function_privilege(r,'atum_private.bot_api_sender_eligible(uuid,text)','EXECUTE'),r||' cannot call the private predicate')
  from unnest(array['public','anon','authenticated','service_role']) r;
select ok(not has_function_privilege(r,'atum.bot_api_ingress_admit(uuid,text,text,text,text,text,jsonb)','EXECUTE')
  and not has_function_privilege(r,'atum.app_bot_host_bots(uuid,text)','EXECUTE')
  and not has_function_privilege(r,'atum.app_bot_catalog(uuid)','EXECUTE'),r||' gains nothing on the redefined functions')
  from unnest(array['public','anon','authenticated']) r;

select * from finish();
rollback;
