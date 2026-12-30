begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(47);

insert into atum.principals(id,kind) values
 ('13600000-0000-4000-8000-000000000001','human'),
 ('13600000-0000-4000-8000-000000000002','human'),
 ('13600000-0000-4000-8000-000000000003','human');
insert into atum.principal_identities(issuer,subject,principal)
 select 'https://mas.example.test',id::text,id from atum.principals where id::text like '13600000%';
insert into atum.apps(id,slug,display_name,verification_tier) values
 ('13600000-0000-4000-8000-000000000010','native-consent-a','Native A','unverified'),
 ('13600000-0000-4000-8000-000000000020','native-consent-b','Native B','unverified');
insert into atum.app_versions(id,app_id,version,runtime_kind,protocol_version,config_digest,status,conformance_status,conformance_evidence_digest)
 select id,id,'1.0.0','internal',2,repeat('a',64),'approved','passed',repeat('b',64)
 from atum.apps where id::text like '13600000%';
update atum.apps set active_version_id=id,status='active',launch_policy='linked_only',connection_required=true
 where id::text like '13600000%';
insert into atum.app_claim_return_uris(app_id,app_version_id,return_uri)
 select id,id,'https://provider.example/linked' from atum.apps where id::text like '13600000%';
select atum.configure_app_launch_eligibility(id,true,'disposable consent test',false)
 from atum.apps where id::text like '13600000%';

create function pg_temp.start_link(who uuid,app uuid) returns uuid language plpgsql as $$
declare ticket text:=encode(extensions.gen_random_bytes(32),'hex'); attempt text:=encode(extensions.gen_random_bytes(32),'hex'); v_id uuid;
begin
 v_id:=(atum.matrix_issue_app_link_initiation_v2(who,app,'desktop',ticket,attempt,'http://127.0.0.1:54321/atum/app-link/'||repeat('P',43),120,1800)->>'initiation_id')::uuid;
 perform atum.bind_app_link_initiation_v2(ticket,attempt);
 return v_id;
end $$;
create function pg_temp.link(who uuid,app uuid) returns void language plpgsql as $$
declare initiation uuid; claim uuid; token text:=encode(extensions.gen_random_bytes(32),'hex');
begin
 initiation:=pg_temp.start_link(who,app);
 claim:=(atum.create_bound_app_claim(app,app,repeat(substr(who::text,36,1),43),gen_random_uuid()::text,
  600,'https://provider.example/linked',token,repeat('c',64),(select provider_attempt_hash from atum.app_link_initiations where id=initiation))->>'claim_id')::uuid;
 if atum.matrix_attach_app_claim(token,repeat('f',64)) is null then raise exception 'fixture attachment failed'; end if;
 perform atum.matrix_confirm_app_link(who,app,initiation,repeat('f',64));
end $$;
select pg_temp.link('13600000-0000-4000-8000-000000000001',id) from atum.apps where id::text like '13600000%';
select pg_temp.link('13600000-0000-4000-8000-000000000002','13600000-0000-4000-8000-000000000010');
select pg_temp.start_link('13600000-0000-4000-8000-000000000003','13600000-0000-4000-8000-000000000010');

select ok(not has_function_privilege('service_role','atum_private.suspend_principal_app_connections()','execute'),
 'lifecycle trigger cannot be called as a public service RPC');
update atum.principals set state='suspended' where id='13600000-0000-4000-8000-000000000001';
select is((select count(*)::int from atum.app_account_links l join atum.app_installations i on i.id=l.installation_id
 where i.principal='13600000-0000-4000-8000-000000000001' and l.authority_state='active'),0,'all app links withdrawn');
select is((select count(*)::int from atum.app_claim_lifecycle_outbox o join atum.app_installations i on i.id=o.installation_id
 where i.principal='13600000-0000-4000-8000-000000000001' and o.event_type='link.unlinked'),2,'each partner gets one durable unlink');
select ok(not exists(select 1 from atum.app_claim_lifecycle_outbox o join atum.app_installations i on i.id=o.installation_id
 where i.principal='13600000-0000-4000-8000-000000000001' and o.event_type='link.unlinked'
 and (o.payload->>'reason'<>'membership_suspended' or o.delivered_at is not null)), 'canonical wire reason without pretending delivery');
select is((select min(link_epoch) from atum.app_installations where principal='13600000-0000-4000-8000-000000000001'),2,'epochs advance once');
select is((select count(*)::int from atum.app_account_links l join atum.app_installations i on i.id=l.installation_id
 where i.principal='13600000-0000-4000-8000-000000000002' and l.authority_state='active'),1,'peer connection untouched');
set local role service_role;
select is(atum.matrix_member_disconnect_app_account('13600000-0000-4000-8000-000000000001','13600000-0000-4000-8000-000000000010')->>'state',
 'unlinked','withdrawal is allowed while suspended');
select throws_ok($$select pg_temp.start_link('13600000-0000-4000-8000-000000000001','13600000-0000-4000-8000-000000000010')$$,
 '42501','matrix_denied','suspended account cannot reconnect');
reset role;
update atum.principals set state='suspended' where id='13600000-0000-4000-8000-000000000001';
select is((select count(*)::int from atum.app_claim_lifecycle_outbox where event_type='link.unlinked'
 and app_id::text like '13600000%'),2,'repeated state assignment emits no duplicate obligation');
update atum.principals set state='active' where id='13600000-0000-4000-8000-000000000001';
select is(atum.matrix_app_connection_state('13600000-0000-4000-8000-000000000001','13600000-0000-4000-8000-000000000010')->>'state',
 'unlinked','reactivation cannot revive grants');
select is(atum.matrix_app_connection_state('13600000-0000-4000-8000-000000000001','13600000-0000-4000-8000-000000000010')->>'cleanup',
 'pending','cleanup remains pending until provider acknowledgement');
select pg_temp.link('13600000-0000-4000-8000-000000000001','13600000-0000-4000-8000-000000000010');
update atum.principals set state='suspended' where id='13600000-0000-4000-8000-000000000001';
select is((select count(*)::int from atum.app_claim_lifecycle_outbox where event_type='link.unlinked'
 and app_id::text like '13600000%'),3,'a new consent epoch gets its own withdrawal');
update atum.principals set state='suspended' where id='13600000-0000-4000-8000-000000000003';
select is((select state from atum.app_link_initiations where principal='13600000-0000-4000-8000-000000000003'),
 'cancelled','pending-only account gets cancellation too');
select is((select ticket_hash from atum.app_link_initiations where principal='13600000-0000-4000-8000-000000000003'),
 null::text,'suspension clears initiation secret digest');
select is((select count(*)::int from atum.app_installations where principal='13600000-0000-4000-8000-000000000003'),0,'cleanup creates no installation');
select ok(not exists(select 1 from atum.app_claim_lifecycle_outbox where app_id::text like '13600000%'
 and payload::text like '%13600000-0000-4000-8000-000000000001%'),'no principal leaks to provider wire');

update atum.principals set state='active' where id='13600000-0000-4000-8000-000000000003';
select set_config('test.native_init',pg_temp.start_link('13600000-0000-4000-8000-000000000003','13600000-0000-4000-8000-000000000010')::text,true);
-- Deterministically model wall-clock reversal: cancelled history looks newer.
update atum.app_link_initiations set
 issued_at=(select issued_at+interval '1 second' from atum.app_link_initiations where id=current_setting('test.native_init')::uuid),
 ticket_expires_at=(select issued_at+interval '120 seconds' from atum.app_link_initiations where id=current_setting('test.native_init')::uuid)
 where principal='13600000-0000-4000-8000-000000000003' and app_id='13600000-0000-4000-8000-000000000010' and state='cancelled';
select is(atum.matrix_app_link_status('13600000-0000-4000-8000-000000000003','13600000-0000-4000-8000-000000000010')->>'initiation_id',
 current_setting('test.native_init'),'live consent wins over later-dated cancelled history');
select set_config('test.native_claim',(atum.create_bound_app_claim('13600000-0000-4000-8000-000000000010','13600000-0000-4000-8000-000000000010',
 repeat('N',43),'native-claim',600,'https://provider.example/linked',repeat('1',64),repeat('2',64),(select provider_attempt_hash from atum.app_link_initiations where id=current_setting('test.native_init')::uuid)))->>'claim_id',true);
select throws_ok($$select atum.matrix_redeem_app_claim(current_setting('test.native_claim')::uuid,'13600000-0000-4000-8000-000000000003',
 'native-without-attach',repeat('3',64),current_setting('test.native_init')::uuid)$$,'42501','matrix_claim_not_attached','claim ID alone cannot authorize redemption');
select throws_ok($$select atum.matrix_confirm_app_link('13600000-0000-4000-8000-000000000002','13600000-0000-4000-8000-000000000010',current_setting('test.native_init')::uuid,repeat('f',64))$$,'42501','matrix_return_denied','wrong principal cannot confirm');
select is(atum.matrix_attach_app_claim(repeat('0',64),repeat('f',64)) is not null,false,'unknown token cannot attach');
select is(atum.matrix_attach_app_claim(repeat('1',64),repeat('f',64)) is not null,true,'same browser possession attaches');
select is(atum.matrix_attach_app_claim(repeat('1',64),repeat('f',64)) is not null,true,'attachment replay is idempotent');
select is(atum.matrix_app_link_status('13600000-0000-4000-8000-000000000003','13600000-0000-4000-8000-000000000010')->>'step',
 'awaiting_confirmation','attachment waits for native consent');
select ok(not (atum.matrix_app_link_status('13600000-0000-4000-8000-000000000003','13600000-0000-4000-8000-000000000010') ? 'claim_id'),'status exposes no claim ID');
select is((select status from atum.app_claims where id=current_setting('test.native_claim')::uuid),'pending','handoff has no grant effect');
insert into auth.users(id,email,email_confirmed_at) values('13600000-0000-4000-8000-000000000003','native-legacy@test.invalid',now());
select atum.ensure_account_membership('13600000-0000-4000-8000-000000000003',decode(repeat('63',32),'hex'),null,1);
select throws_ok($$select atum.redeem_app_claim(current_setting('test.native_claim')::uuid,'13600000-0000-4000-8000-000000000003',
 'legacy-collision',repeat('4',64))$$,'42501','claim_reserved','same UUID in legacy identity cannot steal reserved claim');
select throws_ok($$select atum.matrix_confirm_app_link('13600000-0000-4000-8000-000000000003','13600000-0000-4000-8000-000000000020',
 current_setting('test.native_init')::uuid,repeat('f',64))$$,'42501','matrix_return_denied','wrong app cannot confirm');
select is(atum.matrix_confirm_app_link('13600000-0000-4000-8000-000000000003','13600000-0000-4000-8000-000000000010',
 current_setting('test.native_init')::uuid,repeat('f',64))->>'replay','false','native confirmation commits once');
select is(atum.matrix_confirm_app_link('13600000-0000-4000-8000-000000000003','13600000-0000-4000-8000-000000000010',
 current_setting('test.native_init')::uuid,repeat('f',64))->>'replay','true','lost confirmation response safely replays');
select is((select consent_source from atum.app_link_initiations where id=current_setting('test.native_init')::uuid),'user_confirmation','consent provenance is explicit');
select is((select count(*)::int from atum.app_claim_lifecycle_outbox where claim_id=current_setting('test.native_claim')::uuid),1,'one provider obligation');
select is(atum.matrix_attach_app_claim(repeat('1',64),repeat('f',64)) is not null,false,'consumed initiation cannot accept another handoff');
select ok(not has_function_privilege('authenticated','atum.matrix_confirm_app_link(uuid,uuid,uuid,text)','execute'),'public clients cannot choose a principal');
select ok(has_function_privilege('service_role','atum.matrix_confirm_app_link(uuid,uuid,uuid,text)','execute'),'only verified server boundary confirms');
select set_config('test.native_pending',pg_temp.start_link('13600000-0000-4000-8000-000000000003','13600000-0000-4000-8000-000000000010')::text,true);
select atum.create_bound_app_claim('13600000-0000-4000-8000-000000000020','13600000-0000-4000-8000-000000000020',
 repeat('W',43),'native-wrong-app',600,'https://provider.example/linked',repeat('5',64),repeat('6',64),(select provider_attempt_hash from atum.app_link_initiations where id=current_setting('test.native_pending')::uuid));
select is(atum.matrix_attach_app_claim(repeat('5',64),repeat('f',64)) is not null,false,'wrong app claim cannot attach');
select set_config('test.native_reserved',(atum.create_bound_app_claim('13600000-0000-4000-8000-000000000010','13600000-0000-4000-8000-000000000010',
 repeat('R',43),'native-reserved',600,'https://provider.example/linked',repeat('7',64),repeat('8',64),(select provider_attempt_hash from atum.app_link_initiations where id=current_setting('test.native_pending')::uuid)))->>'claim_id',true);
select is(atum.matrix_attach_app_claim(repeat('7',64),repeat('f',64)) is not null,true,'next attempt can attach its own fresh claim');
select pg_temp.start_link('13600000-0000-4000-8000-000000000003','13600000-0000-4000-8000-000000000010');
select throws_ok($$select atum.matrix_confirm_app_link('13600000-0000-4000-8000-000000000003','13600000-0000-4000-8000-000000000010',
 current_setting('test.native_pending')::uuid,repeat('f',64))$$,'42501','matrix_return_denied','superseded consent cannot confirm');
select throws_ok($$select atum.redeem_app_claim(current_setting('test.native_reserved')::uuid,'13600000-0000-4000-8000-000000000003',
 'legacy-after-supersede',repeat('4',64))$$,'42501','claim_reserved','cancellation never releases the token to a legacy identity');
select set_config('test.native_stale',pg_temp.start_link('13600000-0000-4000-8000-000000000003','13600000-0000-4000-8000-000000000010')::text,true);
select is(atum.matrix_attach_app_claim(repeat('7',64),repeat('f',64)) is not null,false,'old or already-reserved claim cannot attach to a new browser start');
select atum.matrix_member_disconnect_app_account('13600000-0000-4000-8000-000000000003','13600000-0000-4000-8000-000000000010');
select is(atum.matrix_attach_app_claim(repeat('7',64),repeat('f',64)) is not null,false,'withdrawn initiation cannot receive a handoff');
select is(atum.matrix_app_link_status('13600000-0000-4000-8000-000000000003','13600000-0000-4000-8000-000000000010')->>'step','incomplete','withdrawn progress remains truthful');
select ok(not exists(select 1 from atum.app_claim_lifecycle_outbox where claim_id=current_setting('test.native_reserved')::uuid),'no outbox grant without native consent');
select set_config('test.native_gate',(atum.matrix_issue_app_link_initiation_v2('13600000-0000-4000-8000-000000000003',
 '13600000-0000-4000-8000-000000000010','desktop',repeat('d',64),repeat('e',64),'http://127.0.0.1:54321/atum/app-link/'||repeat('P',43),120,1800))->>'initiation_id',true);
select is(atum.bind_app_link_initiation_v2(repeat('d',64),repeat('e',64),false),null::jsonb,'disabled browser flag refuses principal before binding');
select is((select state from atum.app_link_initiations where id=current_setting('test.native_gate')::uuid),'issued','disabled flag does not burn ticket');
select is(atum.bind_app_link_initiation_v2(repeat('d',64),repeat('e',64),true)->>'principal',
 '13600000-0000-4000-8000-000000000003','enabled browser flag binds the same unspent ticket');
select atum.create_bound_app_claim('13600000-0000-4000-8000-000000000010','13600000-0000-4000-8000-000000000010',
 repeat('E',43),'native-expired',600,'https://provider.example/linked',repeat('9',64),repeat('a',64),(select provider_attempt_hash from atum.app_link_initiations where id=current_setting('test.native_gate')::uuid));
update atum.app_link_initiations set bound_at=clock_timestamp()-interval '301 seconds',binding_expires_at=clock_timestamp()-interval '1 second'
 where id=current_setting('test.native_gate')::uuid;
select is(atum.matrix_attach_app_claim(repeat('9',64),repeat('f',64)) is not null,false,'expired browser lease cannot attach');
select is((select state from atum.app_link_initiations where id=current_setting('test.native_gate')::uuid),'expired','expiry observation is durable');
select * from finish();
rollback;
