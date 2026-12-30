begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(16);
-- 0629: the public catalog lists only bots with a bound Matrix identity, and the seed rows start
-- unbound, so this fixture binds Moon and Andy through the operator path.
select atum.app_bot_provision('tap','moon','https://tap.example','TAP340MOON');
select atum.app_bot_provision('tap','andy','https://tap.example','TAP340ANDY');

insert into atum.principals(id,kind,state)
values ('33900000-0000-4000-8000-000000000001','human','active');

select is((select count(*) from atum_private.bot_api_apps),0::bigint,
  'migration does not create or rewrite Bot API authority rows');
select ok(not exists(select 1 from jsonb_array_elements(
  atum.app_bot_catalog('33900000-0000-4000-8000-000000000001')) item
  where item->>'transport_mode' not in('legacy_turn','bot_api') or not item?'transport_mode'),
  'every authenticated user catalog entry has a closed transport mode');
select ok((select bool_and(item->>'transport_mode'='legacy_turn') from jsonb_array_elements(
  atum.app_bot_catalog('33900000-0000-4000-8000-000000000001')) item),
  'apps without an authority row publish the backward-compatible legacy mode');

select is(atum.bot_api_app_register('00000000-0000-4000-8000-000000000002')->>'mode','bot_api',
  'a newly registered external chat app defaults to Bot API');
select is((select transport_mode from atum_private.bot_api_apps
  where app_id='00000000-0000-4000-8000-000000000002'),'bot_api',
  'the Bot API default is stored in the host catalog source of truth');
select is((select item->>'transport_mode' from jsonb_array_elements(
  atum.app_bot_catalog('33900000-0000-4000-8000-000000000001')) item where item->>'slug'='moon'),'bot_api',
  'the authenticated user catalog publishes the stored Bot API mode');

insert into atum_private.bot_api_apps(app_id,bot_id,transport_mode)
values ('00000000-0000-4000-8000-000000000003','00000000-0000-4000-8000-000000000003','legacy_turn');
select is(atum.bot_api_app_register('00000000-0000-4000-8000-000000000003')->>'mode','legacy_turn',
  'registration preserves an existing compatibility-mode row');
select is((select transport_mode from atum_private.bot_api_apps
  where app_id='00000000-0000-4000-8000-000000000003'),'legacy_turn',
  'the new default never rewrites existing rows');
select is((select item->>'transport_mode' from jsonb_array_elements(
  atum.app_bot_catalog('33900000-0000-4000-8000-000000000001')) item where item->>'slug'='andy'),'legacy_turn',
  'the user catalog publishes the explicit compatibility exception');

select is(atum.bot_api_operator_set_mode('00000000-0000-4000-8000-000000000002','legacy_turn',
  '0340 catalog regression')->>'mode','legacy_turn','the existing audited operator path still changes mode');
select is((select item->>'transport_mode' from jsonb_array_elements(
  atum.app_bot_catalog('33900000-0000-4000-8000-000000000001')) item where item->>'slug'='moon'),'legacy_turn',
  'the user catalog follows the audited source-of-truth change');

select ok(has_function_privilege('service_role','atum.app_bot_catalog(uuid)','execute')
  and has_function_privilege('service_role','atum.bot_api_app_register(uuid)','execute'),
  'service role retains both catalog and registration authority');
select ok(not has_function_privilege('public','atum.app_bot_catalog(uuid)','execute')
  and not has_function_privilege('public','atum.bot_api_app_register(uuid)','execute'),
  'PUBLIC has no catalog or registration authority');
select ok(not has_function_privilege('anon','atum.app_bot_catalog(uuid)','execute')
  and not has_function_privilege('authenticated','atum.bot_api_app_register(uuid)','execute'),
  'client database roles cannot bypass the Shell');
select ok((select prosrc like '%left join atum_private.bot_api_apps api%'
  and prosrc like $$%'transport_mode',coalesce(api.transport_mode,'legacy_turn')%$$
  from pg_proc where oid='atum.app_bot_catalog(uuid)'::regprocedure),
  'the user catalog reads the host catalog table and column');
select ok((select prosrc like $$%transport_mode) values(p_app,p_app,'bot_api')%$$
  from pg_proc where oid='atum.bot_api_app_register(uuid)'::regprocedure),
  'new registration selects Bot API explicitly rather than changing the table default');

select * from finish();
rollback;
