begin;
create extension if not exists pgtap with schema extensions;
select plan(12);

create function pg_temp.moon_catalog() returns jsonb language sql stable as $$
  select entry from jsonb_array_elements(atum.desktop_group_addressing_capabilities()->'specialist_catalog') entry
  where entry->>'specialist'='moon';
$$;
create temporary table rollout_flags as select to_jsonb(s) as body from atum_private.group_runtime_settings s;
update atum.apps set room_context_profile='atum.turn-room/1' where slug='moon';
select is(pg_temp.moon_catalog()->'room_supported','true'::jsonb,'v1 remains selectable through the session capability catalog');
create temporary table moon_v1_identity as select pg_temp.moon_catalog()-'room_supported' as body;
update atum.apps set room_context_profile='atum.turn-room/2' where slug='moon';
select is(pg_temp.moon_catalog()->'room_supported','true'::jsonb,'v2 stays selectable through the same catalog');
select is(pg_temp.moon_catalog()-'room_supported',(select body from moon_v1_identity),'v2 preserves the existing app name, symbol and slug');
select is((select room_context_profile from atum.apps where slug='moon'),'atum.turn-room/2','catalog reads do not rewrite provider version');
select is((select to_jsonb(s) from atum_private.group_runtime_settings s),(select body from rollout_flags),'catalog reads preserve execution rollout flags');
update atum.apps set room_context_profile=null where slug='moon';
select is(pg_temp.moon_catalog()->'room_supported','false'::jsonb,'an unadvertised provider stays unavailable');
select ok(not exists(select 1 from jsonb_array_elements(atum.group_specialist_catalog()) entry where entry->>'specialist' in ('troly','legacy')),'reserved legacy providers stay excluded');
select is((select jsonb_agg(entry->>'specialist' order by entry->>'specialist') from jsonb_array_elements(atum.group_specialist_catalog()) entry),
          (select jsonb_agg(entry->>'specialist' order by position) from jsonb_array_elements(atum.group_specialist_catalog()) with ordinality entries(entry,position)),
          'catalog order remains deterministic');
select ok(not has_function_privilege('anon','atum.group_specialist_catalog()','execute'),'anonymous callers cannot enumerate the catalog directly');
select ok(not has_function_privilege('authenticated','atum.group_specialist_catalog()','execute'),'authenticated callers still use the authorized API');
select ok(has_function_privilege('service_role','atum.desktop_group_addressing_capabilities()','execute'),'the existing service role keeps access through the capability wrapper');
select is((select proconfig from pg_proc where oid='atum.group_specialist_catalog()'::regprocedure),array['search_path=""']::text[],'the security-definer search path stays empty');
select * from finish();
rollback;
