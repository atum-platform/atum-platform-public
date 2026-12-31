-- Runs as a superuser (CI: supabase_admin; see the case list in .github/workflows/ci.yml).
-- The seven RPCs are owned by atum_id_owner and executable only by atum_id_provider, so the
-- non-superuser migration role keeps no EXECUTE on them by design.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
select is(atum_id.atum_id_client_states()#>>'{clients,0,status}','dark','reserved Moon is dark');
select ok(not exists(select from atum_id.clients where status<>'dark'),'no active registration');
select is((select count(*)::int from pg_proc p where pronamespace='atum_id'::regnamespace
  and has_function_privilege('atum_id_provider',p.oid,'EXECUTE')),7,'seven provider calls only');
select ok(not exists(select from pg_proc p where pronamespace='atum_id'::regnamespace
  and (has_function_privilege('anon',p.oid,'EXECUTE') or has_function_privilege('authenticated',p.oid,'EXECUTE')
  or has_function_privilege('service_role',p.oid,'EXECUTE') or has_function_privilege('atum_id_login',p.oid,'EXECUTE')
  or (has_function_privilege('atum_id_provider',p.oid,'EXECUTE') and (not p.prosecdef
    or p.proowner<>'atum_id_owner'::regrole or not ('search_path=""'=any(p.proconfig)))))),
  'no PUBLIC, PostgREST or login EXECUTE, empty definer paths');
select ok(not has_schema_privilege(u,'atum_id','USAGE'),u||' cannot resolve the schema')
from unnest(array['anon','authenticated','service_role','atum_id_login']) u;
select ok(not has_table_privilege('atum_id_provider','atum.app_subjects','SELECT,INSERT,UPDATE,DELETE')
  and not has_function_privilege('atum_id_provider','atum_private.require_app_owner(uuid,uuid)','EXECUTE')
  and not has_function_privilege('atum_id_provider','atum.matrix_confirm_app_link(uuid,uuid,uuid,text)','EXECUTE'),
  'no platform surface');
select ok(not exists(select from pg_class r where relnamespace='atum_id'::regnamespace and relkind='r'
  and (not relrowsecurity or (relname not in ('vault','ingress')
    and has_table_privilege('atum_id_provider',r.oid,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE')))),
  'RLS on every table and no direct grant, consent, cohort, replay or registration access');
select ok(not exists(select from pg_roles where rolname in ('atum_id_provider','atum_id_owner','atum_id_login')
  and (rolcanlogin<>(rolname='atum_id_login') or rolsuper or rolbypassrls or rolcreaterole or rolcreatedb or rolreplication or rolinherit))
  and pg_has_role('atum_id_login','atum_id_provider','SET') and not pg_has_role('atum_id_login','atum_id_provider','USAGE')
  and not pg_has_role('atum_id_login','atum_id_owner','SET') and not pg_has_role('atum_id_provider','service_role','SET'),
  'no inheritance, bypass or role escape');
select ok(exists(select from pg_trigger where tgrelid='atum.app_claims'::regclass and tgname='matrix_claim_return_required'
  and tgenabled='O'),'canonical proof trigger active');

create function pg_temp.start_id(uid text,sub text default 'TEST_ONLY_0682') returns jsonb language sql as $$
  select atum_id.atum_id_begin('moon-web',repeat(uid,43),'https://auth.atumplatform.com/',sub,repeat('a',64))
$$;
create function pg_temp.decide(uid text,choice text default 'approve') returns jsonb language sql as $$
  select atum_id.atum_id_authorize(repeat(uid,43),choice,'{"account_terms":1,"app_connection":1}','vi',
    'a37361d848a8a4f073bc8c80dd8eeaaf2230f8f523ad669acc3ab12006564212')
$$;
select is(pg_temp.start_id('a')->>'reason','client_denied','dark refused');
select throws_ok($$select atum_id.atum_id_begin('moon-web','short','https://auth.atumplatform.com/','subject',repeat('a',64))$$,
  '22023','atum_id_invalid_request','malformed interaction');
-- BEGIN PG17 FIXTURE
insert into atum.app_versions(id,app_id,version,runtime_kind,protocol_version,config_digest,status,
  conformance_status,conformance_evidence_digest,conformance_checked_at,approved_at)
values ('68200000-0000-4000-8000-000000000010','00000000-0000-4000-8000-000000000002',
  '682.tap.1','internal',2,repeat('a',64),'approved','passed',repeat('b',64),clock_timestamp(),clock_timestamp());
update atum.apps set active_version_id='68200000-0000-4000-8000-000000000010',
  status='active',launch_policy='linked_only',connection_required=true,disabled_at=null,disabled_reason=null
where id='00000000-0000-4000-8000-000000000002';
insert into atum.app_claim_return_uris(app_id,app_version_id,return_uri)
values ('00000000-0000-4000-8000-000000000002','68200000-0000-4000-8000-000000000010','https://moon.example/linked');
update atum_id.clients set status='cohort',metadata_sha256=repeat('a',64),app_version_id='68200000-0000-4000-8000-000000000010'
where client_id='moon-web';
-- END PG17 FIXTURE
select is(pg_temp.start_id('b')->>'reason','cohort_denied','cohort checked before creation');
select is_empty($$select from atum.principal_identities where subject='TEST_ONLY_0682'$$,'no cohort side effect');
update atum_id.clients set status='live' where client_id='moon-web';
select is(pg_temp.start_id('c')->>'link_state','never_linked','new MAS human');
select is(pg_temp.decide('c','deny')->>'outcome','denied','deny recorded');
select is(pg_temp.decide('c')->>'reason','interaction_denied','no second decision');
select is_empty($$select from atum.app_subjects where principal in (select principal from atum_id.interactions)$$,'no pair for denial');
select is(pg_temp.start_id('d')->>'outcome','consent_required','begin');
select is(atum_id.atum_id_authorize(repeat('d',43),'approve','{"app_connection":1}','vi',repeat('a',64))->>'reason',
  'consent_stale','stale copy or missing acknowledgement');
create temp table flow as select pg_temp.decide('d') approval;
select is(approval->>'outcome','approved','approve') from flow;
select is(length(approval->>'link_attempt'),43,'independent correlation secret') from flow;
select is(atum_id.atum_id_bind_token((approval->>'grant_ref')::uuid,repeat('d',64),now()+interval '250s')->>'completion_authority',
  'true','one-use completion token') from flow;
create function pg_temp.make_claim(secret text,attempt text) returns uuid language sql as $$
  select (atum.create_bound_app_claim('00000000-0000-4000-8000-000000000002','68200000-0000-4000-8000-000000000010',
    repeat(secret,43),'0682-test-'||secret,600,'https://moon.example/linked',repeat(secret,64),repeat('c',64),attempt)->>'claim_id')::uuid
$$;
create temp table binding as select g.*,pg_temp.make_claim('a',g.attempt) claim_id from atum_id.grants g
  join flow f on g.ref=(f.approval->>'grant_ref')::uuid;
create function pg_temp.complete(j text,secret text default 'a') returns jsonb language sql as $$
  select atum_id.atum_id_complete_link(client_id,token,claim_id,repeat(secret,64),repeat(j,24),repeat('e',64)) from binding
$$;
create function pg_temp.status() returns jsonb language sql as $$
  select atum_id.atum_id_claim_status(client_id,claim_id,attempt) from binding
$$;
select is(pg_temp.status()->>'status','open','exact pending claim');
select is(pg_temp.complete('a','b')->>'reason','link_denied','wrong claim token');
select is(pg_temp.complete('a')->>'reason','assertion_replayed','failed proofs spend assertion');
select is_empty($$select from atum.app_link_initiations where origin='atum_id'$$,'no partial initiation');
select is(atum_id.atum_id_claim_status(client_id,claim_id,repeat('f',64))->>'status','unknown','wrong attempt discloses nothing') from binding;
select is(atum_id.atum_id_complete_link(client_id,repeat('f',64),claim_id,repeat('a',64),repeat('u',24),repeat('e',64))->>'reason',
  'token_denied','unknown token') from binding;
select ok(atum.matrix_attach_app_claim(repeat('a',64),repeat('f',64)) is null,'no direct native attach');
select throws_ok($$select atum.matrix_redeem_app_claim(claim_id,principal,'bad-link-proof',repeat('a',64),null)
  from binding$$,'42501','link_initiation_required','unguarded redemption fails');
create temp table native as select (atum.matrix_issue_app_link_initiation_v2(principal,app_id,'desktop',
  repeat('4',64),repeat('5',64),'http://127.0.0.1:54321/atum/app-link/'||repeat('D',43),120,1800)->>'initiation_id')::uuid id from binding;
select is(pg_temp.complete('n')->>'reason','link_denied','active desktop initiation blocks ID');
select is((select state from atum.app_link_initiations join native using(id)),'issued','desktop ticket is not superseded');
select ok(atum.bind_app_link_initiation_v2(repeat('4',64),repeat('5',64),true) is not null,'desktop ticket still binds');
select is(pg_temp.complete('o')->>'reason','link_denied','bound desktop initiation blocks ID');
select is((select state from atum.app_link_initiations join native using(id)),'bound','desktop binding remains intact');
select throws_ok($$update atum.app_link_initiations set return_code_hash=repeat('e',64),return_issued_at=now(),
  return_redirect_uri=null where id in (select id from native)$$,'23514',null,'native proof still requires redirect');
select throws_ok($$update atum.app_link_initiations set return_redirect_uri='https://api.atumplatform.com/atum/app-link/'||repeat('A',43)
  where id in (select id from native)$$,'23514',null,'0258 desktop cannot use iOS redirect');
-- Only the native path can supersede a live native row.
create temp table ios as select (atum.matrix_issue_app_link_initiation_v2(principal,app_id,'ios',
  repeat('6',64),repeat('7',64),'https://api.atumplatform.com/atum/app-link/'||repeat('I',43),120,1800)->>'initiation_id')::uuid id from binding;
select is(pg_temp.complete('p')->>'reason','link_denied','iOS initiation blocks ID');
select is((select state from atum.app_link_initiations join ios using(id)),'issued','iOS ticket remains intact');
update atum.app_link_initiations set issued_at=now()-interval '200 seconds',ticket_expires_at=now()-interval '1 second'
  where id in (select id from ios);
select is(atum_private.observe_app_link_initiation_expiry(id),'expired','native expiry releases the lock') from ios;
select is(pg_temp.start_id('e')->>'link_state','never_linked','simultaneous consent before first commit');
create temp table stale as select pg_temp.decide('e') approval;
select is(atum_id.atum_id_bind_token((approval->>'grant_ref')::uuid,repeat('b',64),now()+interval '250s')->>'outcome',
  'bound','parallel attempt has own token') from stale;
select is(pg_temp.complete('b')->>'outcome','committed','guarded redemption');
select is(pg_temp.complete('c')->>'outcome','replayed','fresh jti exact replay');
select is(pg_temp.complete('d','b')->>'reason','link_conflict','conflicting inputs');
select is(pg_temp.status()->>'status','committed','receipt survives');
select is((select count(*)::int from atum.app_claim_lifecycle_outbox o join binding b on o.claim_id=b.claim_id
  and o.installation_id=b.installation and o.link_epoch=1 and o.wire_profile='atum.app-lifecycle/2'
  and o.event_type='claim.redeemed'),1,'exactly one canonical epoch-1 transition');
select is((select count(*)::int from atum.app_link_initiations i join binding b on b.ref=i.id_grant_ref
  where i.origin='atum_id' and i.return_redirect_uri is null and i.return_code_hash=b.token
    and i.return_issued_at=b.issued_at and i.return_consumed_at is not null and i.state='consumed'),1,
  'return proof and issue time are the bound token');
select throws_ok($$select atum.matrix_confirm_app_link(principal,app_id,id,return_code_hash)
  from atum.app_link_initiations where origin='atum_id'$$,'42501','matrix_return_denied','native confirm rejects ID even with correct proof');
select throws_ok($$select atum.matrix_confirm_app_link_guarded(principal,app_id,id,return_code_hash,'ios',2,'provider_page')
  from atum.app_link_initiations where origin='atum_id'$$,'42501','matrix_return_denied','iOS guarded confirm rejects ID');
select is(atum_id.atum_id_complete_link('moon-web',repeat('b',64),gen_random_uuid(),repeat('c',64),repeat('z',24),repeat('a',64))->>'reason',
  'link_denied','parallel grant at stale epoch cannot link');
select is(pg_temp.start_id('f')->>'link_state','linked','existing link observed');
create temp table linked as select pg_temp.decide('f') approval;
select ok(not (approval ? 'link_attempt') and approval->>'link_epoch'='1' and approval->>'sub'=b.subject,
  'linked login keeps subject with no attempt') from linked cross join binding b;
select is(atum_id.atum_id_bind_token((approval->>'grant_ref')::uuid,repeat('f',64),now()+interval '200s')->>'completion_authority',
  'false','linked token has no authority') from linked;
select is(atum_id.atum_id_bind_token((approval->>'grant_ref')::uuid,repeat('c',64),now()+interval '200s')->>'reason',
  'grant_denied','second bind is refused') from linked;
select ok(revoked_at is not null,'second bind fences grant') from atum_id.grants g join linked on g.ref=(approval->>'grant_ref')::uuid;
select throws_ok('update atum_id.consents set locale=''en''','55000','atum_id_immutable','no rewriting');
select throws_ok('delete from atum_id.consents','55000','atum_id_immutable','no deleting');
select throws_ok('truncate atum_id.receipts','55000','atum_id_immutable','no truncating');
select ok(exists(select from atum_id.consents s join binding b using(interaction)
  where s.acknowledged and s.locale='vi' and s.recorded_at<=clock_timestamp() and s.terms=1
    and s.connection=1 and s.copy_digest='a37361d848a8a4f073bc8c80dd8eeaaf2230f8f523ad669acc3ab12006564212'),
  'immutable receipt includes locale, versions, parties, timestamp and copy');
set constraints all immediate;
select is_empty($$select from atum.matrix_agents where owner in (select principal from binding)$$,'no agent');
select is_empty($$select from atum.matrix_executors where owner in (select principal from binding)$$,'no executor');
select is_empty($$select from atum_private.cloud_enrollments where owner in (select principal from binding)$$,'no cloud enrollment');
select is_empty($$select from ledger.principal_accounts where principal in (select principal from binding)$$,'no ledger account');
select is_empty($$select from ledger.allowance_claims where principal in (select principal from binding)$$,'no allowance claim');
select is_empty($$select from ledger.allowance_identity_bindings where principal in (select principal from binding)$$,'no allowance identity');
select is_empty($$select from atum_private.app_onboarding_first_value_deliveries where principal in (select principal from binding)$$,
  'no onboarding worker job');
set constraints all deferred;
select ok(atum_private.unlink_app_account_owned(app_id,null,principal,'member_disconnected','0682-test-disconnect'),
  'canonical disconnect') from binding;
select is(pg_temp.complete('g')->>'reason','link_denied','stale receipt cannot revive link');
select is(pg_temp.start_id('g')->>'link_state','unlinked','disconnect observed');
select is(pg_temp.decide('g')->>'link_state','unlinked','returning user cannot implicitly reconnect');
select is(atum_id.atum_id_revoke_grant(ref),'{"outcome":"revoked"}'::jsonb,'revoke') from binding;
select is(atum_id.atum_id_revoke_grant(ref),'{"outcome":"revoked"}'::jsonb,'idempotent revoke') from binding;
select is(atum_id.atum_id_revoke_grant(gen_random_uuid()),'{"outcome":"revoked"}'::jsonb,'unknown grant opaque');
select is(pg_temp.complete('h')->>'reason','token_denied','revoked bearer denied');
select is(pg_temp.status()->>'status','committed','status remains committed after revocation');
select is((select count(*)::int from atum.app_claim_lifecycle_outbox o join binding b using(claim_id)),1,'outbox preserved');
insert into atum_id.withdrawals(interaction) select interaction from binding;
select throws_ok('delete from atum_id.withdrawals','55000','atum_id_immutable','withdrawal cannot be erased');
select is_empty($$select from atum_id.grants g join binding b using(principal,client_id) where g.revoked_at is null$$,
  'withdrawal fences remaining grants');
update atum_id.clients set status='disabled';
select is(pg_temp.start_id('i')->>'reason','client_denied','disabled begin');
select is(pg_temp.complete('i')->>'reason','client_denied','disabled completion');
select is(pg_temp.status()->>'reason','client_denied','disabled status');
select is(atum_id.atum_id_bind_token(ref,token,now()+interval '200s')->>'reason','client_denied','disabled exchange') from binding;
-- Independent short-lived grant to distinguish actual fencing from unknown.
update atum_id.clients set status='live' where client_id='moon-web';
select is(atum_id.atum_id_begin('moon-web',repeat('k',43),'https://other.example/','TEST_ONLY_0682',repeat('a',64))->>'reason',
  'identity_denied','untrusted issuer rejected');
select is(pg_temp.start_id('k','TEST_ONLY_0682_NEW')->>'outcome','consent_required','second principal');
select is(atum_id.atum_id_authorize(repeat('k',43),'approve','{"app_connection":1}','vi',
  'a37361d848a8a4f073bc8c80dd8eeaaf2230f8f523ad669acc3ab12006564212')->>'reason',
  'consent_stale','missing current account terms acknowledgement');
create temp table second_flow as select pg_temp.decide('k') approval;
select is(atum_id.atum_id_bind_token((approval->>'grant_ref')::uuid,repeat('8',64),now()+interval '500s')->>'reason',
  'grant_denied','overlong bearer refused') from second_flow;
select is(atum_id.atum_id_bind_token((approval->>'grant_ref')::uuid,repeat('8',64),now()+interval '200s')->>'outcome',
  'bound','second token bound') from second_flow;
create temp table second_claim as select g.*,pg_temp.make_claim('8',g.attempt) claim_id from atum_id.grants g
  join second_flow f on g.ref=(f.approval->>'grant_ref')::uuid;
update atum_id.clients set status='disabled';
update atum_id.clients set status='live';
select is(atum_id.atum_id_claim_status(client_id,claim_id,attempt)->>'status','fenced',
  're-enabling a client never revives its disabled grants') from second_claim;
select is(atum_id.atum_id_complete_link(client_id,token,claim_id,repeat('8',64),repeat('l',24),repeat('a',64))->>'reason',
  'token_denied','no completion after disable and re-enable') from second_claim;
update atum.app_launch_eligible_apps set cohort_gated=true where app_id='00000000-0000-4000-8000-000000000002';
select is(pg_temp.start_id('m','TEST_ONLY_0682_NEW')->>'reason','app_unavailable','platform eligibility remains required');
update atum.app_launch_eligible_apps set cohort_gated=false where app_id='00000000-0000-4000-8000-000000000002';
update atum.principals set state='suspended' where id in (select principal from second_claim);
select is(pg_temp.start_id('m','TEST_ONLY_0682_NEW')->>'reason','identity_denied','inactive principal denied');
insert into atum_id.limits values('ip:'||repeat('b',64),date_trunc('minute',clock_timestamp()),60);
select is(atum_id.atum_id_begin('moon-web',repeat('q',43),'https://auth.atumplatform.com/','TEST_ONLY_LIMIT',repeat('b',64))->>'reason',
  'rate_limited','rate exhaustion returns a committed refusal');
select is_empty($$select from atum.principal_identities where subject='TEST_ONLY_LIMIT'$$,'rate refusal creates nothing');
select * from finish();
rollback;
