begin;
create extension if not exists pgtap with schema extensions;
select plan(27);

select has_table('atum','owner_managed_model_aliases','server-owned managed catalog exists');
select is((select count(*)::integer from atum.owner_managed_model_aliases where access_alias <> 'pet'),3,'catalog has exactly three demo aliases');
select is((select array_agg(display_name||' '||display_version order by sort_order) from atum.owner_managed_model_aliases where access_alias <> 'pet'),
  array['Bình Minh 1.1','Nguyệt Thực 1.0','Nhật Thực 1.0'],'public names and versions are pinned');
select is((select array_agg(provider_model order by sort_order) from atum.owner_managed_model_aliases where access_alias <> 'pet'),
  array['deepseek-v4-flash','deepseek-v4-pro','kimi-k3'],'provider models are fixed server-side');
select ok((select bool_and(enabled) from atum.owner_managed_model_aliases where access_alias <> 'pet'),'all three demo aliases start runnable');
select ok(not has_table_privilege('authenticated','atum.owner_managed_model_aliases','SELECT'),
  'clients cannot inspect provider routing or rates');
select ok(not has_table_privilege('service_role','atum.owner_managed_model_aliases','SELECT'),
  'service role cannot bypass the fixed catalog through table reads');
select ok(has_function_privilege('authenticated','atum.owner_managed_access_state_for_alias(text)','EXECUTE'),
  'authenticated owner may query alias-scoped access');
select ok(not has_function_privilege('anon','atum.owner_managed_access_state_for_alias(text)','EXECUTE'),
  'anonymous callers cannot query access');
select ok(has_function_privilege('authenticated','atum.reserve_owner_managed_alias(text)','EXECUTE'),
  'authenticated owner may request a server-authored alias reservation');
select ok(not has_function_privilege('anon','atum.reserve_owner_managed_alias(text)','EXECUTE'),
  'anonymous callers cannot reserve an alias');

select set_config('request.jwt.claim.sub','62000000-0000-4000-8000-000000000002',true);
select is(atum.owner_managed_access_state_for_alias('nhat-thuc')->>'state','denied',
  'a non-owner remains denied across the expanded catalog');

insert into auth.users (
  id, instance_id, aud, role, email, encrypted_password,
  email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at
) values (
  '62000000-0000-4000-8000-000000000001',
  '00000000-0000-0000-0000-000000000000',
  'authenticated', 'authenticated', 'm62-owner@example.test', '', now(), '{}', '{}', now(), now()
);
insert into atum.account_memberships(user_id, status, email_verified)
values ('62000000-0000-4000-8000-000000000001', 'active', true);

select atum.configure_owner_managed_access('62000000-0000-4000-8000-000000000001','three-tier fixture');
update atum_private.proton_commercial_settings set spending_enabled=true;
select atum.set_owner_managed_dispatch_enabled(true,'three-tier fixture');
select set_config('request.jwt.claim.sub','62000000-0000-4000-8000-000000000001',true);
select is(atum.owner_managed_access_state_for_alias('provider-internal')->>'state',
 'model_unavailable','unknown access aliases fail closed');
select throws_ok($$select atum.reserve_owner_managed_alias('provider-internal')$$,
  '22023','owner_managed_alias_unavailable','unknown reservation aliases fail closed');

select set_config('test.catalog_reservation',(atum.reserve_owner_managed_alias('binh-minh')->>'reservation_id'),true);
select is((select access_alias from atum.owner_managed_reservations where id=current_setting('test.catalog_reservation')::uuid),
  'binh-minh','Bình Minh reservation snapshots its public alias');
select set_config('test.catalog_claim',(select id::text from atum.owner_managed_dispatch_claims
  where reservation_id=current_setting('test.catalog_reservation')::uuid),true);
select is((atum.consume_owner_managed_dispatch_claim(current_setting('test.catalog_claim')::uuid)->>'audience'),
  'atum_managed_model_edge','new claims use the provider-neutral edge audience');
select is((select provider from atum.owner_managed_reservations where id=current_setting('test.catalog_reservation')::uuid),
  'deepseek','Bình Minh snapshots DeepSeek routing');
select is((atum.authorize_owner_managed_provider_call(current_setting('test.catalog_reservation')::uuid,
  '62000000-0000-4000-8000-000000000001',1)->>'provider'),'deepseek',
  'provider authorization projects the snapshotted provider');
select atum.mark_owner_managed_reconciliation(current_setting('test.catalog_reservation')::uuid,'catalog fixture');
select atum.correct_owner_managed_reconciliation(current_setting('test.catalog_reservation')::uuid,0,'catalog fixture cleanup');

-- 0105: grant allowance alone no longer confers Nguyệt access. This fixture
-- models a previously verified funded account while retaining catalog checks.
insert into atum_private.proton_wallets(user_id,funded,balance_protons)
values('62000000-0000-4000-8000-000000000001',true,100000) on conflict(user_id) do update set funded=true,balance_protons=100000;
select set_config('test.catalog_reservation',(atum.reserve_owner_managed_alias('nguyet-thuc')->>'reservation_id'),true);
select is((select access_alias from atum.owner_managed_reservations where id=current_setting('test.catalog_reservation')::uuid),
  'nguyet-thuc','Nguyệt Thực reservation snapshots its public alias');
select is((select rate_cache_hit_100_picodollars from atum.owner_managed_reservations
  where id=current_setting('test.catalog_reservation')::uuid),37::bigint,
  'fractional DeepSeek Pro cache-hit cost rounds up at ledger precision');
select is((select provider_model from atum.owner_managed_reservations where id=current_setting('test.catalog_reservation')::uuid),
  'deepseek-v4-pro','Nguyệt Thực snapshots the Pro model');
select atum.set_owner_managed_dispatch_enabled(false,'catalog fixture cleanup');
select atum.set_owner_managed_dispatch_enabled(true,'catalog fixture continue');

select throws_ok($$select atum.reserve_owner_managed_alias('nhat-thuc')$$,
  '42501','model_reserved','Nhật Thực remains reserved even for funded accounts');
select is((select provider from atum.owner_managed_model_aliases where access_alias='nhat-thuc'),
  'moonshot','reserved Nhật Thực retains its server-owned provider catalog');
select is((select provider_model from atum.owner_managed_model_aliases where access_alias='nhat-thuc'),
  'kimi-k3','reserved Nhật Thực retains its provider model mapping');
select is((select count(*)::integer from atum.owner_managed_reservations where access_alias='nhat-thuc'),
  0,'reserved alias creates no billable reservation');
select is(atum.owner_managed_access_state_for_alias('nhat-thuc')->>'reason','model_reserved',
  'alias-scoped access distinguishes reserved model from exhausted allowance');
select atum.set_owner_managed_dispatch_enabled(false,'catalog fixture cleanup');
select atum.set_owner_managed_dispatch_enabled(true,'legacy compatibility');
select is((atum.reserve_owner_managed_run()->>'access_alias'),'binh-minh',
  'the legacy zero-argument reservation remains a Bình Minh compatibility path');

select * from finish();
rollback;
