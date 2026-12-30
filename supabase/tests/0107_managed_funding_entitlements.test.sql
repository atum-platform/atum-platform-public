begin;
create extension if not exists pgtap with schema extensions;
select plan(23);

select has_function('atum', 'owner_managed_access_state_for_alias', array['text'],
  'the policy-wrapped access state keeps its public signature');
select has_function('atum', 'reserve_owner_managed_alias', array['text'],
  'the policy-wrapped reservation keeps its public signature');
select ok(
  has_function_privilege('authenticated', 'atum.owner_managed_access_state_for_alias(text)', 'EXECUTE')
  and has_function_privilege('authenticated', 'atum.reserve_owner_managed_alias(text)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.authorize_managed_request(uuid,uuid,uuid,integer,text,uuid)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.authorize_owner_managed_provider_call(uuid,uuid,integer)', 'EXECUTE'),
  'only the authenticated owner wrappers and service provider wrapper remain callable'
);
select ok(
  to_regprocedure('atum.reserve_owner_managed_alias_v0104(text)') is null
  and to_regprocedure('atum.authorize_owner_managed_provider_call_v0104(uuid,uuid,integer)') is null
  and to_regprocedure('atum.owner_managed_access_state_for_alias_v0104(text)') is null,
  'obsolete allowance entry points are removed'

);

insert into auth.users(id,instance_id,aud,role,email,encrypted_password,email_confirmed_at,
  raw_app_meta_data,raw_user_meta_data,created_at,updated_at)
values ('10500000-0000-4000-8000-000000000001','00000000-0000-0000-0000-000000000000',
  'authenticated','authenticated','funding-owner@example.test','',now(),'{}','{}',now(),now());
insert into atum.account_memberships(user_id,status,email_verified)
values ('10500000-0000-4000-8000-000000000001','active',true);
select set_config('request.jwt.claim.sub','10500000-0000-4000-8000-000000000001',true);
select atum.set_owner_managed_dispatch_enabled(true, '0105 funding entitlement fixture');
update atum_private.proton_commercial_settings set spending_enabled=true;

select is(atum.owner_managed_access_state_for_alias('binh-minh')->>'state', 'ready',
  'Free eligible accounts retain Bình Minh');
select ok((atum.owner_managed_access_state_for_alias('binh-minh')->>'available_protons')::numeric::bigint > 0,
  'Bình Minh still invokes the established allowance-budget body');
select is((select count(*) from atum.owner_managed_grants
  where subject_id='10500000-0000-4000-8000-000000000001'), 1::bigint,
  'the free Bình Minh read issued an allowance grant');
select is(atum.owner_managed_access_state_for_alias('nguyet-thuc')->>'state', 'denied',
  'an allowance grant alone does not unlock Nguyệt Thực');
select is(atum.owner_managed_access_state_for_alias('nguyet-thuc')->>'reason', 'funding_required',
  'unfunded Nguyệt Thực reports the funding gate');
select is(atum_private.managed_funding_denial('10500000-0000-4000-8000-000000000001', 'binh-minh'), null::text,
  'the funding predicate leaves Bình Minh free');
select is(atum_private.managed_funding_denial('10500000-0000-4000-8000-000000000001', 'nguyet-thuc'), 'funding_required',
  'the funding predicate does not confuse allowance with a funded wallet');
select throws_ok($$select atum.reserve_owner_managed_alias('nguyet-thuc')$$,
  '42501', 'funding_required', 'an unfunded authenticated owner cannot reserve Nguyệt Thực');

create temporary table funding_legacy_fixture(reservation jsonb);
insert into funding_legacy_fixture
select atum.reserve_owner_managed_alias('binh-minh');
update atum.owner_managed_reservations set access_alias='nguyet-thuc'
where id=(select (reservation->>'reservation_id')::uuid from funding_legacy_fixture);
select is((select access_alias from atum.owner_managed_reservations where id=
  (select (reservation->>'reservation_id')::uuid from funding_legacy_fixture)), 'nguyet-thuc',
  'the fixture retains a pre-policy Nguyệt Thực reservation for the funding dispatch check');
select atum.consume_owner_managed_dispatch_claim(
  (select (reservation->>'claim_id')::uuid from funding_legacy_fixture)
);
select throws_ok($$select atum.authorize_owner_managed_provider_call(
  (select (reservation->>'reservation_id')::uuid from funding_legacy_fixture),
  '10500000-0000-4000-8000-000000000001', 1)$$,
  '42501', 'funding_required', 'service dispatch cannot bypass funding on an old reservation');
select is((select count(*) from atum.owner_managed_provider_attempts where reservation_id=
  (select (reservation->>'reservation_id')::uuid from funding_legacy_fixture)), 0::bigint,
  'the denied old reservation produces no provider attempt');

select is((select count(*) from atum_private.proton_wallets
  where user_id='10500000-0000-4000-8000-000000000001' and funded), 0::bigint,
  'a trial wallet does not manufacture funded-model entitlement');
insert into atum_private.proton_wallets(user_id,balance_protons,funded)
values ('10500000-0000-4000-8000-000000000001', 10000, true) on conflict(user_id) do update set funded=true,balance_protons=10000;
select is(atum.owner_managed_access_state_for_alias('nguyet-thuc')->>'state', 'ready',
  'a verified funded wallet unlocks Nguyệt Thực');
select is((select count(*) from atum.owner_managed_grants
  where subject_id='10500000-0000-4000-8000-000000000001'), 1::bigint,
  'funding changes model entitlement without issuing another allowance grant');
select is((atum.authorize_owner_managed_provider_call(
  (select (reservation->>'reservation_id')::uuid from funding_legacy_fixture),
  '10500000-0000-4000-8000-000000000001', 1)->>'provider'), 'deepseek',
  'a funded old reservation reaches the established provider-budget body');
select is((select count(*) from atum.owner_managed_provider_attempts where reservation_id=
  (select (reservation->>'reservation_id')::uuid from funding_legacy_fixture)), 1::bigint,
  'funded dispatch appends one provider authorization attempt');
select is(atum.owner_managed_access_state_for_alias('nhat-thuc')->>'reason', 'model_reserved',
  'Nhật Thực remains reserved even for a funded wallet');
select throws_ok($$select atum.reserve_owner_managed_alias('nhat-thuc')$$,
  '42501', 'model_reserved', 'funding cannot override the Nhật Thực reservation');
select is(atum.owner_managed_access_state_for_alias('binh-minh')->>'state', 'ready',
  'funding does not regress the Free Bình Minh path');

select * from finish();
rollback;
