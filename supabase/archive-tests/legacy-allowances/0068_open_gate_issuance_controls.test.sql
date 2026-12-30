begin;

create extension if not exists pgtap with schema extensions;
select plan(21);

select has_column('atum','owner_managed_model_control','issuance_ceiling_microcredits','global ceiling is configurable');
select has_column('atum','owner_managed_model_control','daily_new_grant_limit','daily grant count is configurable');
select has_column('atum','owner_managed_model_control','starter_grant_microcredits','starter amount is configurable');
select is((select starter_grant_microcredits from atum.owner_managed_model_control where singleton),500000::bigint,
  'open-phase starter amount defaults to 500000 microcredits');
select ok(not has_function_privilege('anon','atum.lookup_handle(text)','EXECUTE'),
  'anonymous handle lookup is revoked');
select ok(not has_function_privilege('authenticated','atum.lookup_handle(text)','EXECUTE'),
  'authenticated has no direct handle-lookup execute (revoked since 0012; search goes through the service-role route)');
select ok(has_function_privilege('service_role','atum.lookup_handle(text)','EXECUTE'),
  'service handle lookup remains available');

insert into auth.users(id,instance_id,aud,role,email,encrypted_password,email_confirmed_at,
  raw_app_meta_data,raw_user_meta_data,created_at,updated_at) values
('68000000-0000-4000-8000-000000000001','00000000-0000-0000-0000-000000000000','authenticated','authenticated','m68-historical@example.test','',now(),'{}','{}',now(),now()),
('68000000-0000-4000-8000-000000000002','00000000-0000-0000-0000-000000000000','authenticated','authenticated','m68-new@example.test','',now(),'{}','{}',now(),now()),
('68000000-0000-4000-8000-000000000003','00000000-0000-0000-0000-000000000000','authenticated','authenticated','m68-ceiling@example.test','',now(),'{}','{}',now(),now()),
('68000000-0000-4000-8000-000000000004','00000000-0000-0000-0000-000000000000','authenticated','authenticated','m68-daily@example.test','',now(),'{}','{}',now(),now());
insert into atum.account_memberships(user_id,status,email_verified) values
('68000000-0000-4000-8000-000000000001','active',true),
('68000000-0000-4000-8000-000000000002','active',true),
('68000000-0000-4000-8000-000000000003','active',true),
('68000000-0000-4000-8000-000000000004','active',true);
update atum_private.beta_access_settings set enforced=false where singleton;

insert into atum.owner_managed_grants(subject_id,issued_microcredits)
values('68000000-0000-4000-8000-000000000001',5000000);
insert into atum.owner_managed_allowance_events(event_key,grant_id,event_type,issued_delta,reason)
select 'issue:'||id,id,'issue',5000000,'historical_v1_fixture'
from atum.owner_managed_grants where subject_id='68000000-0000-4000-8000-000000000001';
select is((select issued_microcredits from atum.owner_managed_grants
  where subject_id='68000000-0000-4000-8000-000000000001'),5000000::bigint,
  'historical 5000000 grant remains untouched');

select set_config('request.jwt.claim.sub','68000000-0000-4000-8000-000000000002',true);
select ok(atum.ensure_public_managed_grant() is not null,'an eligible account receives a new starter grant');
select is((select issued_microcredits from atum.owner_managed_grants
  where subject_id='68000000-0000-4000-8000-000000000002'),500000::bigint,
  'new starter grant uses 500000 microcredits');
select is((select issued_delta from atum.owner_managed_allowance_events event
  join atum.owner_managed_grants grant_row on grant_row.id=event.grant_id
  where grant_row.subject_id='68000000-0000-4000-8000-000000000002' and event.event_type='issue'),500000::bigint,
  'new issuance ledger matches the configured starter amount');

update atum.owner_managed_model_control set dispatch_enabled=true,
  issuance_ceiling_microcredits=(select sum(issued_microcredits)+499999 from atum.owner_managed_grants),
  daily_new_grant_limit=100000,issuance_stop_reason=null where singleton;
select set_config('request.jwt.claim.sub','68000000-0000-4000-8000-000000000003',true);
select is(atum.owner_managed_access_state_for_alias('binh-minh')->>'state','issuance_ceiling',
  'ceiling refusal is a machine-readable access state');
select is((select count(*)::integer from atum.owner_managed_grants
  where subject_id='68000000-0000-4000-8000-000000000003'),0,'ceiling refusal mints no grant');
select ok(not (select dispatch_enabled from atum.owner_managed_model_control where singleton),
  'ceiling refusal auto-disables dispatch');
select ok(exists(select 1 from atum.owner_managed_control_events
  where event_type='disable' and reason='issuance_ceiling' and owner_subject_id='68000000-0000-4000-8000-000000000003'),
  'ceiling refusal appends a control event');
select is((select auth.uid()),'68000000-0000-4000-8000-000000000003'::uuid,
  'issuance refusal does not invalidate the adjacent authenticated session');
select ok(atum.public_managed_subject_eligible('68000000-0000-4000-8000-000000000003'),
  'issuance refusal does not block sign-in-adjacent membership reads');

update atum.owner_managed_model_control set dispatch_enabled=true,issuance_stop_reason=null,
  issuance_ceiling_microcredits=10000000000,
  daily_new_grant_limit=(select count(*) from atum.owner_managed_grants where created_at>=date_trunc('day',now()))
where singleton;
select set_config('request.jwt.claim.sub','68000000-0000-4000-8000-000000000004',true);
select is(atum.owner_managed_access_state_for_alias('binh-minh')->>'state','daily_grant_limit',
  'daily grant limit refusal is machine readable');
select ok(exists(select 1 from atum.owner_managed_control_events
  where event_type='disable' and reason='daily_grant_limit' and owner_subject_id='68000000-0000-4000-8000-000000000004'),
  'daily grant refusal appends a control event');
select is(atum.owner_managed_access_state_for_alias('binh-minh')->>'state','daily_grant_limit',
  'auto-disable reason remains visible in the access projection');
select ok(exists(select 1 from pg_indexes where schemaname='atum'
  and indexname='account_membership_identifiers_active_value_key'),
  'membership identifier sybil index remains present');

select * from finish();
rollback;
