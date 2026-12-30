begin;
set local search_path = public, extensions;
select no_plan();

select ok((select relrowsecurity from pg_class where oid = 'atum_private.app_intake_sessions'::regclass),
  'intake retry material is private and RLS-protected');
select ok(not has_table_privilege('service_role', 'atum_private.app_intake_sessions', 'select,insert,update,delete'),
  'service role accesses intake only through RPCs');
select ok(not has_function_privilege('authenticated',
  'atum.app_bot_intake_provider(uuid,uuid,uuid,text,text,text,boolean)', 'execute'),
  'a signed-in account cannot select a provider identity');
select ok(not has_function_privilege('anon',
  'atum.app_bot_intake_redeem(uuid,uuid,uuid,text,text,uuid,integer,uuid,text)', 'execute'),
  'receipt redemption is not exposed to anonymous SQL callers');

\ir fixtures/app-intake-direct.sql

create temp table intake_results (label text primary key, wire jsonb);
grant select,insert on intake_results to service_role;
select atum.configure_app_launch_eligibility(app, true, 'synthetic intake fixture', false) from intake_apps;
select atum.bot_api_app_register(app) from intake_apps;
select is((select count(*)::integer
  from jsonb_array_elements(atum.app_bot_catalog('59800000-0000-4000-8000-000000000001')) bot
  where bot->>'slug' in (select slug from intake_apps) and bot->>'transport_mode'='bot_api'),
  2, 'normal app catalog admits the test apps as Bot API bots');
insert into intake_results select 'bot-start',
  atum.bot_api_ingress_admit(app,'client_sync','!moon:atum.test','$start','start','!moon:atum.test',
    '{"sender_principal_ref":"59800000-0000-4000-8000-000000000001","timestamp":1796352000,"kind":"start"}')
  from intake_apps where slug='intake-moon-test';
select is((select wire#>>'{update,message,text}' from intake_results where label='bot-start'),'/start',
  'normal Bot API ingress produces a provider Start update');
select is(pg_temp.setup('intake-moon-test')->>'state','connect',
  'direct-intake capability offers exact-account setup without needing a provider text trigger');

select pg_temp.register_link(f, case f.digit when 'a' then '7' else '8' end) from intake_apps f;
select is(pg_temp.setup('intake-moon-test')->>'state','waiting','new link waits for the provider lifecycle receipt');
select is(pg_temp.issue('intake-moon-test'), null::jsonb, 'pending provider link cannot issue a form grant');
update atum.app_claim_lifecycle_outbox set delivered_at = clock_timestamp() where app_id in (select app from intake_apps);
select is(pg_temp.setup('intake-moon-test')->>'initiation_id',
  (select id::text from atum.app_link_initiations where state='consumed' and app_id='59800000-0000-4000-8000-000000000010'),
  'normal setup after Connect returns the exact consumed initiation');
select is(pg_temp.issue('intake-moon-test'), null::jsonb, 'settled link still needs bot disclosure consent');

-- Model a previously settled provider link whose old initiation is unavailable.
-- Its delivered lifecycle event still uniquely identifies the current epoch.
delete from atum_private.app_onboarding_first_value_deliveries where app_id='59800000-0000-4000-8000-000000000020';
delete from atum.app_link_initiations where app_id='59800000-0000-4000-8000-000000000020' and state='consumed';
select is(pg_temp.setup('intake-alt-test')->>'initiation_id',
  (select event_id::text from atum.app_claim_lifecycle_outbox where event_type='claim.redeemed'
    and app_id='59800000-0000-4000-8000-000000000020'),
  'pre-linked setup resumes from the current lifecycle receipt without another provider sign-in');
select atum.app_bot_consent('59800000-0000-4000-8000-000000000001', slug, 1, 'vi', 'desktop') from intake_apps;
set local role service_role;
insert into intake_results values ('moon', pg_temp.issue('intake-moon-test')), ('alt', pg_temp.issue('intake-alt-test','en'));
select ok((select wire->>'profile' = 'atum.app-intake-direct/1' and wire->>'token' ~ '^[A-Za-z0-9_-]{43}$'
    and (wire->>'expires_at')::timestamptz - (wire->>'issued_at')::timestamptz = interval '5 minutes'
    and not (wire ?| array['pairwise_subject','installation_id','principal'])
    from intake_results where label = 'moon'), 'issuance gives an opaque five-minute grant without identity');
select is(pg_temp.issue('intake-moon-test'), (select wire from intake_results where label = 'moon'),
  'issuance retry returns the same grant and binding');
select is(atum.app_bot_intake_issue('59800000-0000-4000-8000-000000000001',
  '59800000-0000-4000-8000-000000000010','59800000-0000-4000-8000-000000000011',repeat('a',64),
  'https://intake-moon-test.example','59800000-0000-4000-8000-000000000100','vi'), null::jsonb,
  'caller cannot substitute a different initiation UUID for the current settled link');
select is(pg_temp.provider('intake-alt-test',(select wire from intake_results where label = 'moon')), null::jsonb,
  'a separate registered app cannot verify the first app grant');
select is(pg_temp.provider('intake-moon-test',(select wire from intake_results where label = 'moon'),
  true,'59800000-0000-4000-8000-000000000022'), null::jsonb, 'another app credential cannot attest');
select is(pg_temp.provider('intake-moon-test',(select wire from intake_results where label = 'moon'),
  false,'59800000-0000-4000-8000-000000000013'), null::jsonb, 'registered credential without launch scope cannot verify');

insert into intake_results select 'verify-moon', pg_temp.provider('intake-moon-test', wire) from intake_results where label='moon';
insert into intake_results select 'verify-alt', pg_temp.provider('intake-alt-test', wire) from intake_results where label='alt';
select ok((select m.wire->>'pairwise_subject' ~ '^ps_' and a.wire->>'pairwise_subject' ~ '^ps_'
  and m.wire->>'pairwise_subject' <> a.wire->>'pairwise_subject'
  and m.wire->>'installation_id' <> a.wire->>'installation_id'
  and m.wire->>'locale' = 'vi' and a.wire->>'locale' = 'en'
  from intake_results m, intake_results a where m.label = 'verify-moon' and a.label = 'verify-alt'),
  'the intended providers learn distinct pairwise subjects and their own locale');
insert into intake_results select 'receipt', pg_temp.provider('intake-moon-test', wire, true) from intake_results where label='moon';
select is(pg_temp.provider('intake-moon-test',(select wire from intake_results where label = 'moon'),true),
  (select wire from intake_results where label = 'receipt'), 'provider retries the same receipt without new completion metadata');
select is(pg_temp.redeem('intake-alt-test',(select wire from intake_results where label = 'receipt')), null::jsonb,
  'receipt is confined to the issuing app');
select is(pg_temp.redeem('intake-moon-test',(select wire from intake_results where label = 'receipt'),
  '59800000-0000-4000-8000-000000000002'), null::jsonb, 'account-switch replay cannot redeem the first owner receipt');
select is(pg_temp.redeem('intake-moon-test',(select wire from intake_results where label = 'receipt'))->>'error','room_pending',
  'a valid receipt cannot insert a canonical room on its own');
reset role;
update atum_private.app_bots set state='paused' where slug='intake-moon-test';
set local role service_role;
select is(atum.app_bot_start('59800000-0000-4000-8000-000000000001','intake-moon-test',
  '59800000-0000-4000-8000-000000000101',null)->>'state','unavailable',
  'a terminal Start reply does not consume the receipt');
reset role;
update atum_private.app_bots set state='active' where slug='intake-moon-test';
set local role service_role;
select is(atum.app_bot_start('59800000-0000-4000-8000-000000000001','intake-moon-test',
  '59800000-0000-4000-8000-000000000101',null)->>'state','unavailable',
  'a terminal Start UUID stays terminal after the app recovers');
select is(atum.app_bot_start('59800000-0000-4000-8000-000000000001','intake-moon-test',
  '59800000-0000-4000-8000-000000000102',null)->>'state','create',
  'a fresh Start UUID can continue the same receipt');
select is(atum.app_bot_start('59800000-0000-4000-8000-000000000001','intake-moon-test',
  '59800000-0000-4000-8000-000000000102',null)->>'state','create',
  'an ambiguous Start initialization safely reuses its request UUID');
select is(atum.app_bot_start('59800000-0000-4000-8000-000000000001','intake-moon-test',
  '59800000-0000-4000-8000-000000000102','!moon:atum.test')->>'roomId','!moon:atum.test',
  'the normal Start authority binds the room using the continuation UUID');
select is(pg_temp.redeem('intake-moon-test',(select wire from intake_results where label = 'receipt'))->>'room_id','!moon:atum.test',
  'first receipt redemption resumes the canonical chat');
select is(pg_temp.redeem('intake-moon-test',(select wire from intake_results where label = 'receipt'))->>'room_id','!moon:atum.test',
  'redemption retry resumes the same room');
select is(pg_temp.redeem('intake-moon-test',(select jsonb_set(wire,'{binding,link_epoch}','999')
  from intake_results where label='receipt')), null::jsonb, 'a modified client binding is refused');

reset role;
update atum_private.app_intake_sessions set issued_at = statement_timestamp() - interval '37 minutes',
  expires_at = statement_timestamp() - interval '32 minutes' where app_id in (select app from intake_apps);
select is(pg_temp.provider('intake-moon-test',(select wire from intake_results where label = 'moon')), null::jsonb,
  'expired grant cannot verify even after successful attestation');
select is(atum.prune_app_intake_sessions(),1,'retention removes the expired session without a receipt');
select is(pg_temp.redeem('intake-moon-test',(select wire from intake_results where label = 'receipt'))->>'room_id','!moon:atum.test',
  'still-current receipt can be redeemed independently of the grant TTL');

insert into intake_results values ('reissued', pg_temp.issue('intake-moon-test'));
select ok((select a.wire->>'token' <> b.wire->>'token' and
  a.wire->'binding' = b.wire->'binding' from intake_results a, intake_results b
  where a.label='moon' and b.label='reissued'), 'reissuance after expiry rotates the token and keeps the session binding');
select is(pg_temp.provider('intake-moon-test',(select wire from intake_results where label='reissued'),true),
  (select wire from intake_results where label='receipt'), 'refreshed grant recovers the committed receipt');
select is(pg_temp.provider('intake-moon-test',(select wire from intake_results where label = 'reissued'))->>'pairwise_subject',
  (select wire->>'pairwise_subject' from intake_results where label = 'verify-moon'),
  'fresh status lookup can reconcile the provider profile for the same linked subject');
insert into intake_results select 'new-receipt', pg_temp.provider('intake-moon-test', wire, true)
  from intake_results where label='reissued';

select atum.app_bot_consent_revoke('59800000-0000-4000-8000-000000000001','intake-moon-test');
select is(pg_temp.provider('intake-moon-test',(select wire from intake_results where label = 'reissued'),true), null::jsonb,
  'provider cannot attest after consent is revoked');
select is(pg_temp.redeem('intake-moon-test',(select wire from intake_results where label = 'new-receipt')), null::jsonb,
  'owner cannot redeem after consent is revoked');
select atum.app_bot_consent('59800000-0000-4000-8000-000000000001','intake-moon-test',1,'vi','ios');
select is(pg_temp.provider('intake-moon-test',(select wire from intake_results where label = 'reissued')), null::jsonb,
  'reaccepting a disclosure does not revive a grant issued under prior consent');

insert into intake_results values ('current', pg_temp.issue('intake-moon-test'));
insert into intake_results select 'current-receipt', pg_temp.provider('intake-moon-test', wire, true)
  from intake_results where label='current';
update atum.app_service_credentials set revoked_at = now() where id = '59800000-0000-4000-8000-000000000012';
select is(pg_temp.provider('intake-moon-test',(select wire from intake_results where label = 'current')), null::jsonb,
  'credential revocation fences provider verification even after HTTP authentication');
select atum.matrix_member_disconnect_app_account('59800000-0000-4000-8000-000000000001',
  '59800000-0000-4000-8000-000000000010');
select is(pg_temp.redeem('intake-moon-test',(select wire from intake_results where label = 'current-receipt')), null::jsonb,
  'disconnected owners cannot redeem a previously attested receipt');
select pg_temp.register_link(f,'9') from intake_apps f where f.slug='intake-moon-test';
update atum.app_claim_lifecycle_outbox set delivered_at = clock_timestamp()
  where app_id='59800000-0000-4000-8000-000000000010' and delivered_at is null;
select is(pg_temp.redeem('intake-moon-test',(select wire from intake_results where label = 'current-receipt')), null::jsonb,
  'receipt cannot cross a settled relink epoch');
select isnt(pg_temp.setup('intake-moon-test')->>'initiation_id',
  (select wire#>>'{binding,initiation_id}' from intake_results where label='current'),
  'post-relink setup derives a fresh initiation from the new settled link');
select ok(pg_temp.issue('intake-moon-test') is not null, 'post-relink setup can issue against the new current link');

insert into atum.app_versions(id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
  manifest_digest, config_digest, status, conformance_status, conformance_evidence_digest)
values ('59800000-0000-4000-8000-000000000029','59800000-0000-4000-8000-000000000020','2.0','remote',
  'https://intake-alt-test.example',2,repeat('e',64),repeat('c',64),'approved','passed',repeat('d',64));
insert into intake_results values ('alt-active', pg_temp.issue('intake-alt-test','en'));
update atum.apps set active_version_id='59800000-0000-4000-8000-000000000029'
  where id='59800000-0000-4000-8000-000000000020';
select is(pg_temp.issue('intake-alt-test','en'), null::jsonb, 'repin fences issue on stale registration');
select is(pg_temp.provider('intake-alt-test',(select wire from intake_results where label = 'alt-active')), null::jsonb,
  'repin fences outstanding provider authority');

select * from finish();
rollback;
