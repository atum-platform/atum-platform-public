begin;
create extension if not exists pgtap with schema extensions;
select plan(9);

insert into auth.users (id, instance_id, aud, role, email, encrypted_password,
  email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
values ('55300000-0000-4000-8000-000000000001', '00000000-0000-0000-0000-000000000000',
  'authenticated', 'authenticated', 'm553-owner@example.test', '', now(), '{}', '{}', now(), now());
insert into atum.account_memberships(user_id, status, email_verified)
values ('55300000-0000-4000-8000-000000000001', 'active', true);
select atum.configure_owner_managed_access('55300000-0000-4000-8000-000000000001', 'usage provenance fixture');
update atum_private.proton_commercial_settings set spending_enabled=true;
select atum.set_owner_managed_dispatch_enabled(true, 'usage provenance fixture');
select set_config('request.jwt.claim.sub', '55300000-0000-4000-8000-000000000001', true);
select set_config('test.usage_reservation', atum.reserve_owner_managed_alias('binh-minh')->>'reservation_id', true);

select is(atum.owner_managed_usage_history(1)->0->>'provider_model',
  (select provider_model from atum.owner_managed_reservations where id=current_setting('test.usage_reservation')::uuid),
  'usage projects the model recorded on the reservation');
select is(atum.owner_managed_usage_history(1)->0->>'access_alias', 'binh-minh', 'compatibility alias is preserved');
select is((atum.owner_managed_usage_history(1)->0->>'quoted_microcredits')::bigint,
  (select quoted_microcredits from atum.owner_managed_reservations where id=current_setting('test.usage_reservation')::uuid),
  'usage projects the existing quote without repricing');
select set_config('request.jwt.claim.sub', '55300000-0000-4000-8000-000000000002', true);
select is(atum.owner_managed_usage_history(1), '[]'::jsonb, 'another caller cannot see the reservation or its pin');
select ok(not has_function_privilege('anon', 'atum.owner_managed_usage_history(integer)', 'EXECUTE'),
  'anonymous access is still denied');

delete from atum_private.cloud_dispatch_policy;
\ir ../../scripts/cloud-file-test-fixture.sql
create function pg_temp.sonnet_eligibility() returns text language sql as $$
  select atum_private.matrix_model_eligibility(current_setting('f.owner')::uuid,
    current_setting('f.agent')::uuid, 'sonnet', 'sonnet')
$$;
select is(pg_temp.sonnet_eligibility(), 'provider_unavailable', 'dormant Sonnet stays unavailable');
update atum_private.matrix_model_catalog set active=true where alias='sonnet';
select is(pg_temp.sonnet_eligibility(), 'model_not_allowed', 'an active row still needs dispatch admission');
update atum_private.cloud_dispatch_policy
  set aliases='["default","nguyet-thuc","nhat-thuc","sonnet"]', model_ceiling_micro_protons=21757248000;
select is(pg_temp.sonnet_eligibility(), 'cost_limit', 'the Terra ceiling cannot cover the full Sonnet hold');
update atum_private.cloud_dispatch_policy set model_ceiling_micro_protons=32845824000;
select is(pg_temp.sonnet_eligibility(), null, 'active dispatch with full hold admits the trusted, consenting owner');
select * from finish();
rollback;
