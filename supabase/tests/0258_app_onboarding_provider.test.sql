begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

select is((select disclosure_version from atum_private.app_bots where slug='moon'),2,
  'Moon 2 to 3 activation remains staged');
select is((select disclosure_version from atum_private.app_bots where slug='andy'),1,
  'Andy 1 to 2 activation remains staged');
select ok(to_regprocedure('atum.matrix_confirm_app_link_guarded(uuid,uuid,uuid,text,text,integer,text)') is not null,
  'guarded confirmation is installed');
select ok(has_function_privilege('service_role','atum.matrix_confirm_app_link_guarded(uuid,uuid,uuid,text,text,integer,text)','execute'),
  'only the verified server boundary may guarded-confirm');
select ok(not has_function_privilege('authenticated','atum.matrix_confirm_app_link_guarded(uuid,uuid,uuid,text,text,integer,text)','execute'),
  'a native bearer cannot call the database grant directly');

select ok(atum_private.valid_matrix_link_return(
  'https://api.atumplatform.com/atum/app-link/'||repeat('A',43),'ios'),
  'the exact iOS associated-domain callback is admitted');
select ok(not atum_private.valid_matrix_link_return(
  'https://api.atumplatform.com/atum/app-link/'||repeat('A',43),'desktop'),
  'a desktop attempt cannot select the iOS callback');
select ok(not atum_private.valid_matrix_link_return(
  'http://127.0.0.1:54321/atum/app-link/'||repeat('A',43),'ios'),
  'an iOS attempt cannot select desktop loopback');
select ok(not atum_private.valid_matrix_link_return(uri,'ios'),'ambiguous iOS callback is refused: '||uri)
from unnest(array[
  'https://api.atumplatform.com:443/atum/app-link/'||repeat('A',43),
  'https://api.atumplatform.com/atum/app-link/'||repeat('A',43)||'/',
  'https://api.atumplatform.com/atum/app-link/'||repeat('A',43)||'?next=bad',
  'https://API.atumplatform.com/atum/app-link/'||repeat('A',43),
  'https://api.atumplatform.com.evil/atum/app-link/'||repeat('A',43)
]) uri;

insert into atum.principals(id,kind) values
  ('25800000-0000-4000-8000-000000000001','human'),
  ('25800000-0000-4000-8000-000000000002','human'),
  ('25800000-0000-4000-8000-000000000003','human');
insert into atum.principal_identities(issuer,subject,principal) values
  ('https://tap.example','TAP258ONE','25800000-0000-4000-8000-000000000001'),
  ('https://tap.example','TAP258TWO','25800000-0000-4000-8000-000000000002'),
  ('https://tap.example','TAP258THREE','25800000-0000-4000-8000-000000000003');
insert into atum.app_versions(
  id,app_id,version,runtime_kind,protocol_version,config_digest,status,
  conformance_status,conformance_evidence_digest,conformance_checked_at,approved_at)
values (
  '25800000-0000-4000-8000-000000000010','00000000-0000-4000-8000-000000000002',
  '258.tap.1','internal',2,repeat('a',64),'approved','passed',repeat('b',64),clock_timestamp(),clock_timestamp());
update atum.apps set active_version_id='25800000-0000-4000-8000-000000000010',
  status='active',launch_policy='linked_only',connection_required=true
where id='00000000-0000-4000-8000-000000000002';
insert into atum.app_claim_return_uris(app_id,app_version_id,return_uri)
values ('00000000-0000-4000-8000-000000000002','25800000-0000-4000-8000-000000000010',
  'https://moon.example/linked');

create function pg_temp.start_ios(who uuid,ticket text,attempt text,nonce text) returns uuid
language plpgsql as $$
declare initiation uuid;
begin
  initiation:=(atum.matrix_issue_app_link_initiation_v2(
    who,'00000000-0000-4000-8000-000000000002','ios',ticket,attempt,
    'https://api.atumplatform.com/atum/app-link/'||nonce,120,1800)->>'initiation_id')::uuid;
  perform atum.bind_app_link_initiation_v2(ticket,attempt,true);
  return initiation;
end $$;
create function pg_temp.provider_claim(token text,attempt text,key text,external_ref text) returns uuid
language sql as $$
  select (atum.create_bound_app_claim(
    '00000000-0000-4000-8000-000000000002','25800000-0000-4000-8000-000000000010',
    external_ref,key,600,'https://moon.example/linked',token,repeat('c',64),attempt)->>'claim_id')::uuid;
$$;

select is(atum.app_bot_consent(
  '25800000-0000-4000-8000-000000000001','moon',2,'zh-hant','ios')->'consent'->>'state',
  'accepted','iOS stores the exact current five-locale disclosure');
select is((select accepted_via from atum_private.app_bot_consents
  where principal='25800000-0000-4000-8000-000000000001' and app_id='00000000-0000-4000-8000-000000000002'),
  'ios','accepted_via is the server-supplied iOS transport');
select is(atum.app_bot_consent(
  '25800000-0000-4000-8000-000000000003','moon',2,'vi')->'consent'->>'state',
  'accepted','the legacy service-only consent overload remains desktop');
select is((select accepted_via from atum_private.app_bot_consents
  where principal='25800000-0000-4000-8000-000000000003' and app_id='00000000-0000-4000-8000-000000000002'),
  'desktop','the old-client fallback remains desktop-derived');
select throws_ok($$select atum.app_bot_consent(
  '25800000-0000-4000-8000-000000000001','moon',2,'fr','ios')$$,
  '22023','app_bot_invalid','an unsupported locale is refused');
select throws_ok($$select atum.app_bot_consent(
  '25800000-0000-4000-8000-000000000001','moon',2,'vi','client-asserted')$$,
  '22023','app_bot_invalid','an unknown accepted_via cannot be stored');

select set_config('p258.success',pg_temp.start_ios(
  '25800000-0000-4000-8000-000000000001',repeat('1',64),repeat('2',64),repeat('A',43))::text,true);
select set_config('p258.success_claim',pg_temp.provider_claim(
  repeat('3',64),repeat('2',64),'0258-success',repeat('M',43))::text,true);
select ok(atum.matrix_attach_app_claim(repeat('3',64),repeat('4',64)) is not null,
  'the provider-attested exact pair attaches to its attempt');
select is(atum.matrix_confirm_app_link_guarded(
  '25800000-0000-4000-8000-000000000001','00000000-0000-4000-8000-000000000002',
  current_setting('p258.success')::uuid,repeat('4',64),'ios',2,'provider_page')->>'replay',
  'false','current chat consent plus the provider page auto-confirms without a final tap');
select is(atum.matrix_confirm_app_link_guarded(
  '25800000-0000-4000-8000-000000000001','00000000-0000-4000-8000-000000000002',
  current_setting('p258.success')::uuid,repeat('4',64),'ios',2,'provider_page')->>'replay',
  'true','the exact confirm safely replays one receipt');
select is((select count(*)::integer from atum.app_claim_lifecycle_outbox
  where claim_id=current_setting('p258.success_claim')::uuid),1,
  'confirm replay emits no second lifecycle grant');

select is(atum.app_bot_consent(
  '25800000-0000-4000-8000-000000000002','moon',2,'ja','ios')->'consent'->>'state',
  'accepted','the second account has its own current consent');
select set_config('p258.old',pg_temp.start_ios(
  '25800000-0000-4000-8000-000000000002',repeat('5',64),repeat('6',64),repeat('B',43))::text,true);
select pg_temp.provider_claim(repeat('7',64),repeat('6',64),'0258-old',repeat('N',43));
select ok(atum.matrix_attach_app_claim(repeat('7',64),repeat('8',64)) is not null,
  'the first live attempt reaches returned state');
select set_config('p258.current',pg_temp.start_ios(
  '25800000-0000-4000-8000-000000000002',repeat('9',64),repeat('a',64),repeat('C',43))::text,true);
select is((select state from atum.app_link_initiations where id=current_setting('p258.old')::uuid),
  'superseded','a fresh Start cancels and supersedes the older live attempt');
select throws_ok($$select atum.matrix_confirm_app_link_guarded(
  '25800000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000002',
  current_setting('p258.old')::uuid,repeat('8',64),'ios',2,'provider_page')$$,
  '42501','matrix_return_denied','a cancelled or older callback cannot confirm the latest sheet');

select set_config('p258.current_claim',pg_temp.provider_claim(
  repeat('b',64),repeat('a',64),'0258-current',repeat('O',43))::text,true);
select ok(atum.matrix_attach_app_claim(repeat('b',64),repeat('d',64)) is not null,
  'the latest attempt accepts only its provider claim');
select throws_ok($$select atum.matrix_confirm_app_link_guarded(
  '25800000-0000-4000-8000-000000000001','00000000-0000-4000-8000-000000000002',
  current_setting('p258.current')::uuid,repeat('d',64),'ios',2,'provider_page')$$,
  '42501','matrix_return_denied','an Atum account switch cannot confirm the prior principal attempt');
select throws_ok($$select atum.matrix_confirm_app_link_guarded(
  '25800000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000002',
  current_setting('p258.current')::uuid,repeat('d',64),'ios',2,'callback')$$,
  '42501','matrix_return_denied','callback possession is not provider-page exact-pair consent');

update atum.app_link_initiations set return_issued_at=clock_timestamp()-interval '601 seconds'
where id=current_setting('p258.current')::uuid;
select throws_ok($$select atum.matrix_confirm_app_link_guarded(
  '25800000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000002',
  current_setting('p258.current')::uuid,repeat('d',64),'ios',2,'provider_page')$$,
  '42501','matrix_return_denied','an expired return cannot confirm');
select ok(atum.matrix_attach_app_claim(repeat('b',64),repeat('e',64)) is not null,
  'the same exact pair may receive one fresh bounded return after expiry');

update atum_private.app_bots set disclosure_version=3 where slug='moon';
select throws_ok($$select atum.matrix_confirm_app_link_guarded(
  '25800000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000002',
  current_setting('p258.current')::uuid,repeat('e',64),'ios',2,'provider_page')$$,
  'PT409','disclosure_version_stale','the displayed disclosure assertion must still be current');
select throws_ok($$select atum.matrix_confirm_app_link_guarded(
  '25800000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000002',
  current_setting('p258.current')::uuid,repeat('e',64),'ios',3,'provider_page')$$,
  'PT409','disclosure_version_stale','a guessed current version cannot replace a stale stored acceptance');
select is((select status from atum.app_claims where id=current_setting('p258.current_claim')::uuid),
  'pending','every refused edge leaves the provider claim unredeemed');

select * from finish();
rollback;
