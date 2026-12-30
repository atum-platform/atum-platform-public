-- 0649: Declared turn-outcome policy and shared-memory flag on atum_private.app_bots
-- (Plug-and-Play Platform Architecture Wave A, Slice A1, PR 2).
-- Verifies schema columns, seed backfill, CHECK constraints, client-trust privileges,
-- host/public catalog & turn-outcome behavior for seeded bots, and a synthetic 4th bot
-- operating purely from declared policy columns with zero slug hardcoding.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(82);

\set viewer '64900000-0000-4000-8000-000000000001'
\set host '64900000-0000-4000-8000-0000000000f1'
\set canary '64900000-0000-4000-8000-0000000000c1'
\set canary_p '64900000-0000-4000-8000-0000000000c2'
\set acme '64900000-0000-4000-8000-0000000000a1'

-- A dormant row inserted without specifying the four policy columns takes the safe empty defaults.
insert into atum.apps(id,slug,display_name,verification_tier,status)
values(:'canary','policy-canary','Policy Canary','unverified','disabled');
insert into atum.principals(id,kind) values(:'canary_p','app');
insert into atum_private.app_bots(app_id,slug,principal,handle,display_name,avatar_path,avatar_sha256,
  direct_profile,group_profile,disclosure_version,open_route,purchase_route,state)
values(:'canary','policy_canary',:'canary_p','policy_canary_bot','Policy Canary',
  '/specialists/moon-bot.png',repeat('c',64),'atum.turn-memory/1','atum.turn-room/1',1,'chat','chat','paused');
insert into atum_private.app_bot_devices(app_id,generation,device_id)
values(:'canary',1,'ATUM_APP_BOT_POLICY_CANARY_1');

-- Synthetic 4th app enrolled via the operator function.
insert into atum.apps(id,slug,display_name,verification_tier,status)
values(:'acme','acme','Acme','unverified','disabled');
select atum.app_bot_enroll('tap',:'acme','/specialists/acme-bot.png',repeat('d',64),1,'purchase',false);

-- 1. Declared columns and seed backfill -----------------------------------------------------------
select is((select array_agg(slug order by slug) from atum_private.app_bots where open_shared_memory),
  array['moon'],'open_shared_memory is true for Moon alone over every enrolled row');
select is((select array_agg(slug order by slug) from atum_private.app_bots where canonical_retrieval),
  array['andy','moon'],'canonical_retrieval is true for Moon and Andy alone');
select is((select safe_retry_codes from atum_private.app_bots where slug='moon'),
  array['turn_busy']::text[],'Moon safe_retry_codes backfilled to {turn_busy}');
select is((select safe_retry_codes from atum_private.app_bots where slug='andy'),
  array['busy']::text[],'Andy safe_retry_codes backfilled to {busy}');
select is((select safe_retry_codes from atum_private.app_bots where slug='skinexa'),
  '{}'::text[],'Skinexa safe_retry_codes defaults to empty array');
select is((select safe_retry_codes from atum_private.app_bots where slug='policy_canary'),
  '{}'::text[],'dormant canary safe_retry_codes defaults to empty array');
select is((select outcome_actions from atum_private.app_bots where slug='moon'),
  '{"app_timeout":"open_app_route"}'::jsonb,'Moon outcome_actions backfilled');
select is((select outcome_actions from atum_private.app_bots where slug='andy'),
  '{}'::jsonb,'Andy outcome_actions defaults to empty object');
select is((select outcome_actions from atum_private.app_bots where slug='skinexa'),
  '{"guest_limit_reached":"connect_account","quota_unavailable":"retry_later","busy":"wait","outcome_unknown":"acknowledge_unknown"}'::jsonb,
  'Skinexa outcome_actions backfilled');
select is((select outcome_actions from atum_private.app_bots where slug='policy_canary'),
  '{}'::jsonb,'dormant canary outcome_actions defaults to empty object');
select is((select row(open_shared_memory,safe_retry_codes,canonical_retrieval,outcome_actions)::text
    from atum_private.app_bots where slug='acme'),
  '(f,{},f,{})','operator-enrolled bot starts with safe empty policy defaults');

-- 2. NOT NULL and CHECK constraints ---------------------------------------------------------------
select throws_ok($$update atum_private.app_bots set open_shared_memory=null where slug='acme'$$,
  '23502',null,'open_shared_memory is NOT NULL');
select throws_ok($$update atum_private.app_bots set canonical_retrieval=null where slug='acme'$$,
  '23502',null,'canonical_retrieval is NOT NULL');
select throws_ok($$update atum_private.app_bots set safe_retry_codes=null where slug='acme'$$,
  '23502',null,'safe_retry_codes is NOT NULL');
select throws_ok($$update atum_private.app_bots set outcome_actions=null where slug='acme'$$,
  '23502',null,'outcome_actions is NOT NULL');

select throws_ok(format($$update atum_private.app_bots set safe_retry_codes=%s where slug='acme'$$,expr),
  '23514',null,'safe_retry_codes rejects '||label)
from (values
  ('unknown code app_unavailable',$$array['app_unavailable']::text[]$$),
  ('unknown code deadline',$$array['deadline']::text[]$$),
  ('empty string element',$$array['']::text[]$$),
  ('null element',$$array['busy',null]::text[]$$),
  ('duplicate code',$$array['busy','busy']::text[]$$),
  ('2D array',$$array[array['busy']]::text[]$$)
) v(label,expr);

select throws_ok(format($$update atum_private.app_bots set outcome_actions=%L::jsonb where slug='acme'$$,val),
  '23514',null,'outcome_actions rejects non-object '||val)
from unnest(array['[]','null','"wait"','42','true']) val;

select throws_ok(format($$update atum_private.app_bots set outcome_actions=%L::jsonb where slug='acme'$$,val),
  '23514',null,'outcome_actions rejects unknown key '||val)
from unnest(array[
  '{"unknown_code":"wait"}',
  '{"__proto__":"wait"}',
  '{"reply":"wait"}',
  '{"undeliverable":"wait"}'
]) val;

select throws_ok(format($$update atum_private.app_bots set outcome_actions=%L::jsonb where slug='acme'$$,val),
  '23514',null,'outcome_actions rejects invalid value '||val)
from unnest(array[
  '{"busy":"open_url"}',
  '{"busy":""}',
  '{"busy":null}',
  '{"busy":true}',
  '{"busy":1}',
  '{"busy":["wait"]}'
]) val;

update atum_private.app_bots set safe_retry_codes=array['turn_busy','busy'] where slug='acme';
select is((select safe_retry_codes from atum_private.app_bots where slug='acme'),
  array['turn_busy','busy']::text[],'safe_retry_codes accepts both allowed closed codes');

update atum_private.app_bots set outcome_actions='{
  "needs_setup":"open_setup","link_pending":"retry_later","needs_intake":"open_app_route",
  "allowance_exhausted":"open_app_route","guest_limit_reached":"connect_account",
  "quota_unavailable":"retry_later","busy":"wait","rate_limited":"wait",
  "app_unavailable":"retry_later","app_timeout":"open_app_route","outcome_unknown":"acknowledge_unknown",
  "missed_while_offline":"retry_later","sent_before_link":"connect_account",
  "groups_unavailable":"open_bot_dm","superseded":"wait","conflict":"acknowledge_unknown"
}'::jsonb where slug='acme';
select is((select count(*)::integer from jsonb_object_keys(
    (select outcome_actions from atum_private.app_bots where slug='acme'))),
  16,'outcome_actions accepts all 16 closed outcome codes across all 7 closed action kinds');

-- 3. Client-trust privilege invariants ------------------------------------------------------------
select ok(
  not has_column_privilege(r,'atum_private.app_bots','open_shared_memory','SELECT,INSERT,UPDATE')
  and not has_column_privilege(r,'atum_private.app_bots','safe_retry_codes','SELECT,INSERT,UPDATE')
  and not has_column_privilege(r,'atum_private.app_bots','canonical_retrieval','SELECT,INSERT,UPDATE')
  and not has_column_privilege(r,'atum_private.app_bots','outcome_actions','SELECT,INSERT,UPDATE'),
  r||' has no privilege on the four policy columns')
from unnest(array['anon','authenticated','service_role']) r;

select ok(
  not has_function_privilege(r,'atum_private.app_bot_safe_retry_codes_valid(text[])','EXECUTE')
  and not has_function_privilege(r,'atum_private.app_bot_outcome_actions_valid(jsonb)','EXECUTE'),
  r||' cannot execute private policy validators')
from unnest(array['public','anon','authenticated','service_role']) r;

select ok(
  not has_function_privilege(r,'atum.app_bot_host_bots(uuid,text)','EXECUTE')
  and not has_function_privilege(r,'atum.app_bot_catalog(uuid)','EXECUTE')
  and not has_function_privilege(r,'atum.app_bot_turn_outcome(uuid,text,text,text)','EXECUTE'),
  r||' cannot execute the redefined functions')
from unnest(array['public','anon','authenticated']) r;

select ok(
  has_function_privilege('service_role','atum.app_bot_host_bots(uuid,text)','EXECUTE')
  and has_function_privilege('service_role','atum.app_bot_catalog(uuid)','EXECUTE')
  and has_function_privilege('service_role','atum.app_bot_turn_outcome(uuid,text,text,text)','EXECUTE'),
  'service_role retains EXECUTE on the three redefined functions');

-- 4. Host and public catalog projections for seeded bots ------------------------------------------
insert into atum.principals(id,kind,state) values(:'viewer','human','active');
select atum.app_bot_host_add('tap',:'host',repeat('a',64));
select atum.app_bot_provision('tap','moon','https://tap.example','TAP649MOON');
select atum.app_bot_provision('tap','andy','https://tap.example','TAP649ANDY');
select atum.app_bot_provision('tap','skinexa','https://tap.example','TAP649SKINEXA');

create temporary table host_rows as
  select x from jsonb_array_elements(atum.app_bot_host_bots(:'host',repeat('a',64))->'bots') x;

select ok((select bool_and(
  jsonb_typeof(x->'open_shared_memory')='boolean'
  and jsonb_typeof(x->'safe_retry_codes')='array'
  and jsonb_typeof(x->'canonical_retrieval')='boolean'
  and jsonb_typeof(x->'outcome_actions')='object'
) from host_rows),'every host row carries all four policy keys with exact JSON types');

select is((select jsonb_build_object(
    'open_shared_memory',x->'open_shared_memory','safe_retry_codes',x->'safe_retry_codes',
    'canonical_retrieval',x->'canonical_retrieval','outcome_actions',x->'outcome_actions')
  from host_rows where x->>'slug'='moon'),
  '{"open_shared_memory":true,"safe_retry_codes":["turn_busy"],"canonical_retrieval":true,"outcome_actions":{"app_timeout":"open_app_route"}}'::jsonb,
  'Moon host projection carries exact declared policy');

select is((select jsonb_build_object(
    'open_shared_memory',x->'open_shared_memory','safe_retry_codes',x->'safe_retry_codes',
    'canonical_retrieval',x->'canonical_retrieval','outcome_actions',x->'outcome_actions')
  from host_rows where x->>'slug'='andy'),
  '{"open_shared_memory":false,"safe_retry_codes":["busy"],"canonical_retrieval":true,"outcome_actions":{}}'::jsonb,
  'Andy host projection carries exact declared policy');

select ok((select
  x->'open_shared_memory'='false'::jsonb
  and x->'safe_retry_codes'='[]'::jsonb
  and x->'canonical_retrieval'='false'::jsonb
  and x->'outcome_actions'='{"guest_limit_reached":"connect_account","quota_unavailable":"retry_later","busy":"wait","outcome_unknown":"acknowledge_unknown"}'::jsonb
  and x->'transport_mode'='null'::jsonb
  and x->'bot_id'='null'::jsonb
  from host_rows where x->>'slug'='skinexa'),
  'Skinexa host projection carries exact policy and preserves null transport left join');

select is((select array_agg(k order by k) from jsonb_array_elements(atum.app_bot_catalog(:'viewer')) x,
    jsonb_object_keys(x) k where x->>'slug'='moon'),
  array['avatar','consent','device','device_generation','direct_profile','disclosure_version','display_name','groups',
    'guest_enabled','handle','open_route_id','open_shared_memory','purchase_route_id','slug','state','transport_mode','user_id','v'],
  'public catalog keeps the exact 18-key set and never leaks host-only policy columns');

select is((select jsonb_object_agg(x->>'slug', x->'open_shared_memory')
    from jsonb_array_elements(atum.app_bot_catalog(:'viewer')) x
    where x->>'slug' in ('moon','andy','skinexa')),
  '{"moon":true,"andy":false,"skinexa":false}'::jsonb,
  'public catalog projects open_shared_memory for seeded bots from column');

-- 5. app_bot_turn_outcome for seeded bots ---------------------------------------------------------
create function pg_temp.put_turn(p_slug text,p_event text,p_state text,p_outcome text) returns void language plpgsql as $$
declare v_app uuid;
begin
  select app_id into v_app from atum_private.app_bots where slug=p_slug;
  insert into atum_private.app_bot_turns(
    app_id,room_id,event_id,request_hash,event_at,sender_matrix_user,sender_device,
    sender_principal,payer_principal,room_kind,invocation_kind,profile,locale,state,outcome_code)
  values(v_app,'!tap649:atum.test',p_event,repeat('1',64),clock_timestamp(),'@viewer649:atum.test','DEV1',
    '64900000-0000-4000-8000-000000000001','64900000-0000-4000-8000-000000000001',
    'direct','direct','atum.turn-memory/1','vi',p_state,p_outcome);
end $$;

select pg_temp.put_turn('skinexa','$sk-glr','notice','guest_limit_reached'),
       pg_temp.put_turn('skinexa','$sk-qu','notice','quota_unavailable'),
       pg_temp.put_turn('skinexa','$sk-busy','notice','busy'),
       pg_temp.put_turn('skinexa','$sk-unk','notice','outcome_unknown'),
       pg_temp.put_turn('skinexa','$sk-to','notice','app_timeout'),
       pg_temp.put_turn('moon','$m-to','notice','app_timeout'),
       pg_temp.put_turn('moon','$m-busy','notice','busy'),
       pg_temp.put_turn('andy','$a-to','notice','app_timeout'),
       pg_temp.put_turn('andy','$a-ns','notice','needs_setup'),
       pg_temp.put_turn('andy','$a-gu','notice','groups_unavailable'),
       pg_temp.put_turn('andy','$a-ni','notice','needs_intake'),
       pg_temp.put_turn('andy','$a-ae','notice','allowance_exhausted');

select is(atum.app_bot_turn_outcome(:'viewer','skinexa','!tap649:atum.test','$sk-glr')->'action',
  '{"kind":"connect_account","app":"skinexa"}'::jsonb,'Skinexa guest_limit_reached -> connect_account');
select is(atum.app_bot_turn_outcome(:'viewer','skinexa','!tap649:atum.test','$sk-qu')->'action',
  '{"kind":"retry_later"}'::jsonb,'Skinexa quota_unavailable -> retry_later');
select is(atum.app_bot_turn_outcome(:'viewer','skinexa','!tap649:atum.test','$sk-busy')->'action',
  '{"kind":"wait"}'::jsonb,'Skinexa busy -> wait');
select is(atum.app_bot_turn_outcome(:'viewer','skinexa','!tap649:atum.test','$sk-unk')->'action',
  '{"kind":"acknowledge_unknown"}'::jsonb,'Skinexa outcome_unknown -> acknowledge_unknown');
select is(atum.app_bot_turn_outcome(:'viewer','skinexa','!tap649:atum.test','$sk-to')->'action',
  'null'::jsonb,'Skinexa app_timeout -> null');
select is(atum.app_bot_turn_outcome(:'viewer','moon','!tap649:atum.test','$m-to')->'action',
  '{"kind":"open_app_route","app":"moon","route_id":"chat"}'::jsonb,'Moon app_timeout -> open_app_route');
select is(atum.app_bot_turn_outcome(:'viewer','moon','!tap649:atum.test','$m-busy')->'action',
  'null'::jsonb,'Moon busy -> null');
select is(atum.app_bot_turn_outcome(:'viewer','andy','!tap649:atum.test','$a-to')->'action',
  'null'::jsonb,'Andy app_timeout -> null');
select is(atum.app_bot_turn_outcome(:'viewer','andy','!tap649:atum.test','$a-ns')->'action',
  '{"kind":"open_setup","app":"andy"}'::jsonb,'Andy needs_setup -> default open_setup');
select is(atum.app_bot_turn_outcome(:'viewer','andy','!tap649:atum.test','$a-gu')->'action',
  '{"kind":"open_bot_dm","app":"andy"}'::jsonb,'Andy groups_unavailable -> default open_bot_dm');
select is(atum.app_bot_turn_outcome(:'viewer','andy','!tap649:atum.test','$a-ni')->'action',
  '{"kind":"open_app_route","app":"andy","route_id":"chat"}'::jsonb,'Andy needs_intake -> default open_app_route');
select is(atum.app_bot_turn_outcome(:'viewer','andy','!tap649:atum.test','$a-ae')->'action',
  '{"kind":"open_app_route","app":"andy","route_id":"chat"}'::jsonb,'Andy allowance_exhausted -> purchase_route');

-- 6. Synthetic 4th bot (`acme`) and zero-slug-hardcoding proof ------------------------------------
update atum_private.app_bots
set open_shared_memory=true,
    safe_retry_codes=array['turn_busy','busy'],
    canonical_retrieval=true,
    outcome_actions='{
      "rate_limited":"retry_later",
      "app_unavailable":"connect_account",
      "app_timeout":"open_app_route",
      "busy":"wait",
      "outcome_unknown":"acknowledge_unknown",
      "allowance_exhausted":"open_app_route",
      "needs_setup":"open_bot_dm"
    }'::jsonb
where slug='acme';
select atum.app_bot_provision('tap','acme','https://tap.example','TAP649ACME');

select ok((select
  x->'open_shared_memory'='true'::jsonb
  and x->'safe_retry_codes'='["turn_busy","busy"]'::jsonb
  and x->'canonical_retrieval'='true'::jsonb
  and x->'outcome_actions'->'rate_limited'='"retry_later"'::jsonb
  and x->'transport_mode'='null'::jsonb
  and x->'bot_id'='null'::jsonb
  from jsonb_array_elements(atum.app_bot_host_bots(:'host',repeat('a',64))->'bots') x
  where x->>'slug'='acme'),
  'synthetic 4th bot host projection carries custom policy columns with null transport');

select is((select x->'open_shared_memory'
    from jsonb_array_elements(atum.app_bot_catalog(:'viewer')) x where x->>'slug'='acme'),
  'true'::jsonb,'synthetic 4th bot open_shared_memory comes purely from DB column');

select pg_temp.put_turn('acme','$ac-rl','notice','rate_limited'),
       pg_temp.put_turn('acme','$ac-au','notice','app_unavailable'),
       pg_temp.put_turn('acme','$ac-to','notice','app_timeout'),
       pg_temp.put_turn('acme','$ac-busy','notice','busy'),
       pg_temp.put_turn('acme','$ac-unk','notice','outcome_unknown'),
       pg_temp.put_turn('acme','$ac-ae','notice','allowance_exhausted'),
       pg_temp.put_turn('acme','$ac-ns','notice','needs_setup'),
       pg_temp.put_turn('acme','$ac-ni','notice','needs_intake'),
       pg_temp.put_turn('acme','$ac-gu','notice','groups_unavailable'),
       pg_temp.put_turn('acme','$ac-lp','notice','link_pending'),
       pg_temp.put_turn('acme','$ac-und','undeliverable','reply'),
       pg_temp.put_turn('acme','$ac-ans','answered','reply');

select is(atum.app_bot_turn_outcome(:'viewer','acme','!tap649:atum.test','$ac-rl')->'action',
  '{"kind":"retry_later"}'::jsonb,'acme rate_limited -> declared retry_later');
select is(atum.app_bot_turn_outcome(:'viewer','acme','!tap649:atum.test','$ac-au')->'action',
  '{"kind":"connect_account","app":"acme"}'::jsonb,'acme app_unavailable -> declared connect_account');
select is(atum.app_bot_turn_outcome(:'viewer','acme','!tap649:atum.test','$ac-to')->'action',
  '{"kind":"open_app_route","app":"acme","route_id":"chat"}'::jsonb,'acme app_timeout -> declared open_app_route(chat)');
select is(atum.app_bot_turn_outcome(:'viewer','acme','!tap649:atum.test','$ac-busy')->'action',
  '{"kind":"wait"}'::jsonb,'acme busy -> declared wait');
select is(atum.app_bot_turn_outcome(:'viewer','acme','!tap649:atum.test','$ac-unk')->'action',
  '{"kind":"acknowledge_unknown"}'::jsonb,'acme outcome_unknown -> declared acknowledge_unknown');
select is(atum.app_bot_turn_outcome(:'viewer','acme','!tap649:atum.test','$ac-ae')->'action',
  '{"kind":"open_app_route","app":"acme","route_id":"purchase"}'::jsonb,'acme allowance_exhausted -> declared open_app_route uses purchase_route');
select is(atum.app_bot_turn_outcome(:'viewer','acme','!tap649:atum.test','$ac-ns')->'action',
  '{"kind":"open_bot_dm","app":"acme"}'::jsonb,'acme declared needs_setup overrides shared default');
select is(atum.app_bot_turn_outcome(:'viewer','acme','!tap649:atum.test','$ac-ni')->'action',
  '{"kind":"open_app_route","app":"acme","route_id":"chat"}'::jsonb,'acme undeclared needs_intake uses shared default');
select is(atum.app_bot_turn_outcome(:'viewer','acme','!tap649:atum.test','$ac-gu')->'action',
  '{"kind":"open_bot_dm","app":"acme"}'::jsonb,'acme undeclared groups_unavailable uses shared default');
select is(atum.app_bot_turn_outcome(:'viewer','acme','!tap649:atum.test','$ac-lp')->'action',
  'null'::jsonb,'acme undeclared link_pending -> null');
select is(atum.app_bot_turn_outcome(:'viewer','acme','!tap649:atum.test','$ac-und'),
  '{"profile":"atum.app-bot-outcome/1","state":"undeliverable","code":"undeliverable","action":null,"locale":"vi"}'::jsonb,
  'acme undeliverable turn preserves exact outcome envelope');
select is(atum.app_bot_turn_outcome(:'viewer','acme','!tap649:atum.test','$ac-ans'),
  '{"profile":"atum.app-bot-outcome/1","state":"answered","code":null,"action":null,"locale":"vi"}'::jsonb,
  'acme answered turn preserves exact outcome envelope');

-- Flipping Moon's DB policy columns changes both catalog and turn_outcome immediately (zero slug hardcoding).
update atum_private.app_bots set open_shared_memory=false, outcome_actions='{}'::jsonb where slug='moon';
select ok(
  (select x->'open_shared_memory' from jsonb_array_elements(atum.app_bot_catalog(:'viewer')) x where x->>'slug'='moon')='false'::jsonb
  and (atum.app_bot_turn_outcome(:'viewer','moon','!tap649:atum.test','$m-to')->'action')='null'::jsonb,
  'updating Moon DB policy columns changes app_bot_catalog and app_bot_turn_outcome immediately (no slug hardcoding)');

select * from finish();
rollback;
