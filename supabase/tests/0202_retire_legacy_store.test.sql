begin;
create extension if not exists pgtap with schema extensions;
set local search_path = extensions, pg_catalog, public;
select plan(13);

create temporary table retired_functions(signature text) on commit drop;
insert into retired_functions values
  ('atum.desktop_store_catalog(uuid)'),
  ('atum.desktop_purchase_catalog_item(uuid,uuid,integer,uuid,uuid)'),
  ('atum.desktop_catalog_entitlements(uuid)'),
  ('atum.desktop_hire_agent(uuid,uuid,uuid,integer,uuid,boolean)'),
  ('atum.publish_store_catalog(jsonb,text,uuid)');

select is((select count(*) from retired_functions where to_regprocedure(signature) is not null), 5::bigint,
  'the five retired Store functions are preserved for historical recovery');
select is((select count(*) from retired_functions where has_function_privilege('public', signature, 'EXECUTE')), 0::bigint,
  'PUBLIC cannot execute any retired Store function');
select is((select count(*) from retired_functions where has_function_privilege('anon', signature, 'EXECUTE')), 0::bigint,
  'anon cannot execute any retired Store function');
select is((select count(*) from retired_functions where has_function_privilege('authenticated', signature, 'EXECUTE')), 0::bigint,
  'authenticated cannot execute any retired Store function');
select is((select count(*) from retired_functions where has_function_privilege('service_role', signature, 'EXECUTE')), 0::bigint,
  'service_role cannot execute any retired Store function');

select ok(to_regclass('atum_private.catalog_entitlements') is not null,
  'catalog entitlements history is retained');
select ok(to_regclass('atum_private.catalog_purchases') is not null,
  'catalog purchases history is retained');
select ok(to_regclass('atum_private.agent_hires') is not null,
  'agent hiring history is retained');

select is((select checkout_enabled from atum_private.proton_commercial_settings where singleton), false,
  '0191 keeps legacy checkout disabled');
select is((select spending_enabled from atum_private.proton_commercial_settings where singleton), false,
  '0191 keeps legacy Store and hiring spending disabled');
select ok(has_function_privilege('service_role', 'atum.desktop_catalog_purchase(uuid,uuid)', 'EXECUTE'),
  'service_role retains historical purchase lookup');
select lives_ok(
  $$update atum_private.proton_commercial_settings set spending_enabled=true where singleton$$,
  'Store retirement does not constrain the shared managed-inference spending switch'
);

do $$
begin
  set local role service_role;
  begin
    perform atum.desktop_store_catalog('20200000-0000-4000-8000-000000000001');
    raise exception 'service_role reached retired Store catalog';
  exception when insufficient_privilege then null;
  end;
  begin
    perform atum.desktop_purchase_catalog_item(
      '20200000-0000-4000-8000-000000000001',
      '20200000-0000-4000-8000-000000000002', 1,
      '20200000-0000-4000-8000-000000000003',
      '20200000-0000-4000-8000-000000000004');
    raise exception 'service_role reached retired purchase';
  exception when insufficient_privilege then null;
  end;
  begin
    perform atum.desktop_catalog_entitlements('20200000-0000-4000-8000-000000000001');
    raise exception 'service_role reached retired entitlements';
  exception when insufficient_privilege then null;
  end;
  begin
    perform atum.publish_store_catalog('{}'::jsonb, 'retirement refusal proof', null);
    raise exception 'service_role reached retired publication';
  exception when insufficient_privilege then null;
  end;
  begin
    perform atum.desktop_hire_agent(
      '20200000-0000-4000-8000-000000000001',
      '20200000-0000-4000-8000-000000000002',
      '20200000-0000-4000-8000-000000000003',
      1,
      '20200000-0000-4000-8000-000000000004',
      true
    );
    raise exception 'service_role reached retired hiring';
  exception when insufficient_privilege then null;
  end;
  reset role;
end $$;
reset role;
select pass('service_role cannot call retired Store or hiring even when shared spending is enabled');

select * from finish();
rollback;
