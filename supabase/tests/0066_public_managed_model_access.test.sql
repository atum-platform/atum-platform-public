begin;

create extension if not exists pgtap with schema extensions;
select plan(44);

select has_function('atum', 'public_managed_subject_eligible', array['uuid'],
  'public eligibility has one exact-subject internal predicate');
select ok((select prosecdef from pg_proc where oid =
  'atum.public_managed_subject_eligible(uuid)'::regprocedure),
  'the eligibility predicate can inspect private entry authority');
select ok((select proconfig @> array['search_path=""'] from pg_proc where oid =
  'atum.public_managed_subject_eligible(uuid)'::regprocedure),
  'the eligibility predicate pins an empty search path');
select ok(not has_function_privilege('authenticated',
  'atum.public_managed_subject_eligible(uuid)', 'EXECUTE'),
  'clients cannot probe eligibility for arbitrary subjects');
select ok(not has_function_privilege('service_role',
  'atum.public_managed_subject_eligible(uuid)', 'EXECUTE'),
  'service authority cannot invoke the eligibility predicate directly');

select has_function('atum_private', 'ensure_managed_usage_context', array[]::text[],
  'public managed access has one caller-bound lazy provisioning helper');
select ok((select prosecdef from pg_proc where oid =
  'atum_private.ensure_managed_usage_context()'::regprocedure),
  'lazy provisioning uses definer authority over private grant tables');
select ok((select proconfig @> array['search_path=""'] from pg_proc where oid =
  'atum_private.ensure_managed_usage_context()'::regprocedure),
  'lazy provisioning pins an empty search path');
select ok(not has_function_privilege('authenticated',
  'atum_private.ensure_managed_usage_context()', 'EXECUTE'),
  'clients cannot call the internal provisioning helper directly');
select ok(not has_function_privilege('service_role',
  'atum_private.ensure_managed_usage_context()', 'EXECUTE'),
  'service authority cannot mint arbitrary caller grants through the helper');
select is((select provolatile::text from pg_proc where oid =
  'atum.owner_managed_access_state_for_alias(text)'::regprocedure), 'v',
  'access lookup is explicitly volatile because first access may provision');
select is((select count(*)::integer from atum.owner_managed_grants), 0,
  'migration itself fabricates no starter grant');
select throws_ok($$select atum.owner_managed_access_state_for_alias('binh-minh')$$,
  '42501', 'authentication_required',
  'an unauthenticated direct RPC cannot query or mint managed access');

insert into auth.users (
  id, instance_id, aud, role, email, encrypted_password,
  email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at
) values
  ('65000000-0000-4000-8000-000000000001', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'm65-one@example.test', '', now(), '{}', '{}', now(), now()),
  ('65000000-0000-4000-8000-000000000002', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'm65-two@example.test', '', now(), '{}', '{}', now(), now()),
  ('65000000-0000-4000-8000-000000000003', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'm65-beta-denied@example.test', '', now(), '{}', '{}', now(), now()),
  ('65000000-0000-4000-8000-000000000004', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'm65-no-membership@example.test', '', now(), '{}', '{}', now(), now()),
  ('65000000-0000-4000-8000-000000000005', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'm65-revoked@example.test', '', now(), '{}', '{}', now(), now());

insert into atum.account_memberships(user_id, status, email_verified)
values
  ('65000000-0000-4000-8000-000000000001', 'active', true),
  ('65000000-0000-4000-8000-000000000002', 'active', true),
  ('65000000-0000-4000-8000-000000000003', 'active', true),
  ('65000000-0000-4000-8000-000000000005', 'active', true);

update atum_private.proton_commercial_settings set spending_enabled=true;
update atum_private.beta_access_settings set enforced = true where singleton;
insert into atum_private.beta_access_allowlist(user_id, note)
values
  ('65000000-0000-4000-8000-000000000001', 'm65 eligible one'),
  ('65000000-0000-4000-8000-000000000002', 'm65 eligible two'),
  ('65000000-0000-4000-8000-000000000004', 'm65 missing membership'),
  ('65000000-0000-4000-8000-000000000005', 'm65 revoked grant');

select set_config('request.jwt.claim.sub', '65000000-0000-4000-8000-000000000001', true);
select is(atum.owner_managed_access_state_for_alias('binh-minh')->>'state', 'service_paused',
  'an eligible first account receives a grant while the global switch remains visible');
select is((select count(*)::integer from atum.owner_managed_grants
  where subject_id = '65000000-0000-4000-8000-000000000001'), 1,
  'first access provisions exactly one account-bound grant');
select is((select count(*)::integer from atum.owner_managed_allowance_events
  where event_type = 'issue'), 0,
  'first access appends no legacy allowance issuance');
select is(atum.owner_managed_access_state_for_alias('binh-minh')->>'state', 'service_paused',
  'repeated access remains stable before dispatch is enabled');
select is((select count(*)::integer from atum.owner_managed_grants) * 10
    + (select count(*)::integer from atum.owner_managed_allowance_events where event_type = 'issue'),
  10, 'repeated access is idempotent and never issues legacy allowance');

select atum.set_owner_managed_dispatch_enabled(true, 'm65 public fixture');
select ok((select dispatch_enabled and owner_subject_id is null
  from atum.owner_managed_model_control where singleton),
  'the global switch can enable public access without a configured owner');
select is(atum.owner_managed_access_state_for_alias('binh-minh')->>'state', 'ready',
  'the first eligible account is ready after global enablement');

select set_config('request.jwt.claim.sub', '65000000-0000-4000-8000-000000000002', true);
select is(atum.owner_managed_access_state_for_alias('binh-minh')->>'state', 'ready',
  'a second eligible Free account independently receives Bình Minh access');
select is((select count(*)::integer from atum.owner_managed_grants), 2,
  'two eligible accounts hold two independent grants');
select ok((select bool_and(issued_microcredits = 0) from atum.owner_managed_grants),
  'every public starter grant stays inside the bounded allowance (0068 made the amount configurable; new grants mint the configured starter, historical grants keep 5000000)');

select set_config('test.m65_reservation',
  (atum.reserve_owner_managed_alias('binh-minh')->>'reservation_id'), true);
select is((select access_alias from atum.owner_managed_reservations
  where id = current_setting('test.m65_reservation')::uuid), 'binh-minh',
  'the second account can reserve the default public model');

select set_config('request.jwt.claim.sub', '65000000-0000-4000-8000-000000000001', true);
select is((atum.owner_managed_access_state_for_alias('binh-minh')->>'held_protons')::numeric::bigint, 0::bigint,
  'one account never observes another account allowance hold');

select set_config('request.jwt.claim.sub', '65000000-0000-4000-8000-000000000002', true);
select ok((atum.owner_managed_access_state_for_alias('binh-minh')->>'held_protons')::numeric::bigint = 0,
  'the reserving account holds no funds until provider admission');
select set_config('test.m65_claim', (select id::text from atum.owner_managed_dispatch_claims
  where reservation_id = current_setting('test.m65_reservation')::uuid), true);

select set_config('request.jwt.claim.sub', '65000000-0000-4000-8000-000000000001', true);
select throws_ok(format(
  'select atum.consume_owner_managed_dispatch_claim(%L::uuid)', current_setting('test.m65_claim')
), '42501', 'owner_managed_claim_denied',
  'a different eligible account cannot consume another account claim');

select set_config('request.jwt.claim.sub', '65000000-0000-4000-8000-000000000002', true);
update atum.account_memberships
set status = 'suspended', suspended_at = now(), suspension_reason = 'm65 consume gate'
where user_id = '65000000-0000-4000-8000-000000000002';
select throws_ok(format(
  'select atum.consume_owner_managed_dispatch_claim(%L::uuid)', current_setting('test.m65_claim')
), '42501', 'owner_managed_claim_denied',
  'membership loss after reservation blocks claim consumption');
update atum.account_memberships
set status = 'active', suspended_at = null, suspension_reason = null
where user_id = '65000000-0000-4000-8000-000000000002';
select is((atum.consume_owner_managed_dispatch_claim(current_setting('test.m65_claim')::uuid)->>'subject_id'),
  '65000000-0000-4000-8000-000000000002',
  'the bound account consumes its own claim');
update atum.owner_managed_grants set status = 'revoked'
where subject_id = '65000000-0000-4000-8000-000000000002';
select throws_ok(format(
  'select atum.authorize_owner_managed_provider_call(%L::uuid,%L::uuid,1)',
  current_setting('test.m65_reservation'), '65000000-0000-4000-8000-000000000002'
), '42501', 'owner_managed_denied',
  'grant revocation after consumption blocks provider authorization');
update atum.owner_managed_grants set status = 'active'
where subject_id = '65000000-0000-4000-8000-000000000002';
select throws_ok(format(
  'select atum.authorize_owner_managed_provider_call(%L::uuid,%L::uuid,1)',
  current_setting('test.m65_reservation'), '65000000-0000-4000-8000-000000000001'
), '22023', 'owner_managed_reservation_invalid',
  'service dispatch cannot substitute a different eligible subject');
select is((atum.authorize_owner_managed_provider_call(
  current_setting('test.m65_reservation')::uuid,
  '65000000-0000-4000-8000-000000000002', 1
)->>'provider'), 'deepseek',
  'service dispatch accepts the exact non-founder reservation subject');
select atum.mark_owner_managed_reconciliation(
  current_setting('test.m65_reservation')::uuid, 'm65 fixture cleanup');
select atum.correct_owner_managed_reconciliation(
  current_setting('test.m65_reservation')::uuid, 0, 'm65 fixture cleanup');
select is(atum.owner_managed_access_state_for_alias('binh-minh')->>'state', 'ready',
  'the second account returns to ready after bounded reconciliation');

select set_config('request.jwt.claim.sub', '65000000-0000-4000-8000-000000000003', true);
select is(atum.owner_managed_access_state_for_alias('binh-minh')->>'state', 'denied',
  'an active membership outside the enforced beta remains denied');
select is((select count(*)::integer from atum.owner_managed_grants
  where subject_id = '65000000-0000-4000-8000-000000000003'), 0,
  'beta denial creates no starter grant');

select set_config('request.jwt.claim.sub', '65000000-0000-4000-8000-000000000004', true);
select is(atum.owner_managed_access_state_for_alias('binh-minh')->>'state', 'denied',
  'an allowlisted Auth user without active membership remains denied');
select is((select count(*)::integer from atum.owner_managed_grants
  where subject_id = '65000000-0000-4000-8000-000000000004'), 0,
  'membership denial creates no starter grant');

insert into atum.owner_managed_grants(subject_id, issued_microcredits, status)
values ('65000000-0000-4000-8000-000000000005', 5000000, 'revoked');
select set_config('request.jwt.claim.sub', '65000000-0000-4000-8000-000000000005', true);
select is(atum.owner_managed_access_state_for_alias('binh-minh')->>'state', 'denied',
  'an explicitly revoked account is not silently re-enrolled');
select is((select count(*)::integer from atum.owner_managed_allowance_events event
  join atum.owner_managed_grants grant_row on grant_row.id = event.grant_id
  where grant_row.subject_id = '65000000-0000-4000-8000-000000000005'), 0,
  'revoked access appends no replacement issuance');

select set_config('request.jwt.claim.sub', '65000000-0000-4000-8000-000000000001', true);
select is(atum.owner_managed_access_state()->>'state', 'ready',
  'the legacy zero-argument access RPC follows the public Bình Minh path');
select is((atum.reserve_owner_managed_run()->>'access_alias'), 'binh-minh',
  'the legacy zero-argument reservation RPC follows the public Bình Minh path');
select atum.set_owner_managed_dispatch_enabled(false, 'm65 global stop');
select is(atum.owner_managed_access_state_for_alias('binh-minh')->>'state', 'service_paused',
  'the existing global kill switch still blocks every public account');
select ok(not has_table_privilege('authenticated', 'atum.owner_managed_grants', 'SELECT'),
  'public access does not expose the private grant ledger');
select ok(not has_function_privilege('anon',
  'atum.owner_managed_access_state_for_alias(text)', 'EXECUTE'),
  'anonymous callers still cannot query managed access');

select * from finish();
rollback;
