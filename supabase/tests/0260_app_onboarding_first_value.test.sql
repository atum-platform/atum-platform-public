begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

select has_table('atum_private','app_onboarding_first_value_deliveries',
  'the durable first-value delivery table exists');
select ok((select relrowsecurity from pg_class
  where oid='atum_private.app_onboarding_first_value_deliveries'::regclass),
  'the delivery ledger has RLS enabled');
select ok(not has_table_privilege(r,'atum_private.app_onboarding_first_value_deliveries','SELECT,INSERT,UPDATE,DELETE'),
  r||' has no direct delivery-ledger access')
from unnest(array['anon','authenticated','service_role']) r;
select ok(has_function_privilege('service_role','atum.claim_app_onboarding_first_value_delivery(integer,text)','EXECUTE')
  and has_function_privilege('service_role','atum.prepare_app_onboarding_first_value_delivery(uuid,uuid,jsonb)','EXECUTE')
  and has_function_privilege('service_role','atum.settle_app_onboarding_first_value_delivery(uuid,uuid,boolean,text,text,text,text,integer)','EXECUTE'),
  'the server worker receives claim, content preparation and settlement entry points');
select ok(not has_function_privilege('authenticated','atum.claim_app_onboarding_first_value_delivery(integer,text)','EXECUTE')
  and not has_function_privilege('authenticated','atum.prepare_app_onboarding_first_value_delivery(uuid,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('anon','atum.prepare_app_onboarding_first_value_delivery(uuid,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('anon','atum.settle_app_onboarding_first_value_delivery(uuid,uuid,boolean,text,text,text,text,integer)','EXECUTE'),
  'native and anonymous clients cannot operate delivery state');

insert into atum.principals(id,kind) values('25900000-0000-4000-8000-000000000001','human');
insert into atum.principal_identities(issuer,subject,principal)
values('https://tap.example','TAP259','25900000-0000-4000-8000-000000000001');
insert into atum.app_versions(
  id,app_id,version,runtime_kind,protocol_version,config_digest,status,
  conformance_status,conformance_evidence_digest,conformance_checked_at,approved_at)
values('25900000-0000-4000-8000-000000000010','00000000-0000-4000-8000-000000000002',
  '259.tap.1','internal',2,repeat('a',64),'approved','passed',repeat('b',64),clock_timestamp(),clock_timestamp());
update atum.apps set active_version_id='25900000-0000-4000-8000-000000000010',
  status='active',launch_policy='linked_only',connection_required=true
where id='00000000-0000-4000-8000-000000000002';
insert into atum.app_claim_return_uris(app_id,app_version_id,return_uri)
values('00000000-0000-4000-8000-000000000002','25900000-0000-4000-8000-000000000010',
  'https://moon.example/linked');
update atum_private.app_bots set issuer='https://mas.tap/',mas_user='TAP259MOON',
  matrix_user='@app-moon:atumplatform.com',state='active' where slug='moon';

select is(atum.app_bot_consent('25900000-0000-4000-8000-000000000001','moon',2,'vi','ios')
  ->'consent'->>'state','accepted','current Moon consent is recorded before linking');

select set_config('p259.initiation',(atum.matrix_issue_app_link_initiation_v2(
  '25900000-0000-4000-8000-000000000001','00000000-0000-4000-8000-000000000002','ios',
  repeat('1',64),repeat('2',64),'https://api.atumplatform.com/atum/app-link/'||repeat('A',43),120,1800)
  ->>'initiation_id'),true);
select ok(atum.bind_app_link_initiation_v2(repeat('1',64),repeat('2',64),true) is not null,
  'the exact attempt is provider-bound');
select set_config('p259.claim',(atum.create_bound_app_claim(
  '00000000-0000-4000-8000-000000000002','25900000-0000-4000-8000-000000000010',
  repeat('M',43),'0260-first-value',600,'https://moon.example/linked',repeat('3',64),repeat('c',64),repeat('2',64))
  ->>'claim_id'),true);
select ok(atum.matrix_attach_app_claim(repeat('3',64),repeat('4',64)) is not null,
  'the provider-attested pair is attached');

select is(atum.matrix_confirm_app_link_guarded(
  '25900000-0000-4000-8000-000000000001','00000000-0000-4000-8000-000000000002',
  current_setting('p259.initiation')::uuid,repeat('4',64),'ios',2,'provider_page')->>'replay',
  'false','the first confirmation commits the link');
select is((select count(*)::integer from atum_private.app_onboarding_first_value_deliveries
  where principal='25900000-0000-4000-8000-000000000001'
    and app_id='00000000-0000-4000-8000-000000000002'
    and initiation_id=current_setting('p259.initiation')::uuid),1,
  'link confirmation transactionally inserts one first-value obligation');
select is(atum.matrix_confirm_app_link_guarded(
  '25900000-0000-4000-8000-000000000001','00000000-0000-4000-8000-000000000002',
  current_setting('p259.initiation')::uuid,repeat('4',64),'ios',2,'provider_page')->>'replay',
  'true','duplicate confirmation replays the existing link receipt');
select is((select count(*)::integer from atum_private.app_onboarding_first_value_deliveries
  where claim_id=current_setting('p259.claim')::uuid),1,
  'duplicate confirmation cannot create a second delivery');

select is(atum.claim_app_onboarding_first_value_delivery(60),null::jsonb,
  'delivery does not outrun a missing canonical room');
select ok(atum_private.canonical_room_record('25900000-0000-4000-8000-000000000001',
  '00000000-0000-4000-8000-000000000002',null,'!moon259:atumplatform.com'),
  'the server records the canonical app room');
select is(atum.claim_app_onboarding_first_value_delivery(60),null::jsonb,
  'delivery still waits for the existing lifecycle readiness receipt');

update atum.app_claim_lifecycle_outbox set delivered_at=clock_timestamp()
where claim_id=current_setting('p259.claim')::uuid and event_type='claim.redeemed';
select set_config('p259.lease',atum.claim_app_onboarding_first_value_delivery(60)::text,true);
select is((current_setting('p259.lease')::jsonb)->>'app_slug','moon',
  'readiness releases the Moon delivery through the shared worker');
select is((current_setting('p259.lease')::jsonb)->>'room_id','!moon259:atumplatform.com',
  'the worker receives only the server-resolved canonical room');
select is((current_setting('p259.lease')::jsonb)->>'bot_user_id','@app-moon:atumplatform.com',
  'the worker is pinned to the existing Moon bot identity');
select ok(not (current_setting('p259.lease')::jsonb ?| array['principal','user_id','email','external_account_ref']),
  'the provider lease exposes no Atum person or raw app-account identity');

select is(atum.settle_app_onboarding_first_value_delivery(
  ((current_setting('p259.lease')::jsonb)->>'delivery_id')::uuid,
  ((current_setting('p259.lease')::jsonb)->>'lease_token')::uuid,
  false,null,null,null,'provider_unavailable',5),
  'retry_scheduled','a provider failure records retryable state without touching the link');
select is((select state from atum_private.app_onboarding_first_value_deliveries
  where claim_id=current_setting('p259.claim')::uuid),'pending','failure returns the durable row to pending');
select is((select last_error_code from atum_private.app_onboarding_first_value_deliveries
  where claim_id=current_setting('p259.claim')::uuid),'provider_unavailable','the bounded failure code is retained');
select is(atum.matrix_app_connection_state('25900000-0000-4000-8000-000000000001',
  '00000000-0000-4000-8000-000000000002')->>'readiness','ready',
  'first-value failure never blocks the already-ready link');

update atum_private.app_onboarding_first_value_deliveries set next_attempt_at=clock_timestamp()-interval '1 second'
where claim_id=current_setting('p259.claim')::uuid;
select set_config('p259.retry',atum.claim_app_onboarding_first_value_delivery(60)::text,true);
select is(((current_setting('p259.retry')::jsonb)->>'delivery_id'),
  ((current_setting('p259.lease')::jsonb)->>'delivery_id'),
  'retry reuses the stable database delivery id');
select is(atum.settle_app_onboarding_first_value_delivery(
  ((current_setting('p259.retry')::jsonb)->>'delivery_id')::uuid,
  ((current_setting('p259.retry')::jsonb)->>'lease_token')::uuid,
  true,'$moon-first-value','returning',repeat('d',64),null,30),
  'delivered','the validated bot-send receipt settles delivery');
select is((select attempts from atum_private.app_onboarding_first_value_deliveries
  where claim_id=current_setting('p259.claim')::uuid),2,'retry attempts are durable');
select is((select event_id from atum_private.app_onboarding_first_value_deliveries
  where claim_id=current_setting('p259.claim')::uuid),'$moon-first-value','the real Matrix event id is retained');
select is(atum.claim_app_onboarding_first_value_delivery(60),null::jsonb,
  'a delivered obligation is never claimed again');

select * from finish();
rollback;
