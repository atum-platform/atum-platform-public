begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

insert into atum.principals(id,kind) values
 ('13700000-0000-4000-8000-000000000001','human'),
 ('13700000-0000-4000-8000-000000000002','human');
insert into atum.principal_identities(issuer,subject,principal)
 select 'https://mas.example.test',id::text,id from atum.principals where id::text like '13700000%';
insert into atum.apps(id,slug,display_name,verification_tier)
 values('13700000-0000-4000-8000-000000000010','return-binding','Return binding','unverified');
insert into atum.app_versions(id,app_id,version,runtime_kind,protocol_version,config_digest,status,conformance_status,conformance_evidence_digest)
 values('13700000-0000-4000-8000-000000000010','13700000-0000-4000-8000-000000000010','1.0.0','internal',2,repeat('a',64),'approved','passed',repeat('b',64));
update atum.apps set active_version_id=id,status='active',launch_policy='linked_only',connection_required=true
 where id='13700000-0000-4000-8000-000000000010';
insert into atum.app_claim_return_uris(app_id,app_version_id,return_uri)
 values('13700000-0000-4000-8000-000000000010','13700000-0000-4000-8000-000000000010','https://provider.example/linked');
select atum.configure_app_launch_eligibility('13700000-0000-4000-8000-000000000010',true,'disposable binding test',false);

create function pg_temp.start_link(who uuid,ticket text,attempt text) returns uuid language plpgsql as $$
declare id uuid;
begin
 id:=(atum.matrix_issue_app_link_initiation_v2(who,'13700000-0000-4000-8000-000000000010','desktop',ticket,attempt,
  'http://127.0.0.1:54321/atum/app-link/'||repeat('P',43),120,1800)->>'initiation_id')::uuid;
 perform atum.bind_app_link_initiation_v2(ticket,attempt);
 return id;
end $$;
create function pg_temp.claim(token text,attempt text,key text) returns uuid language sql as $$
 select (atum.create_bound_app_claim('13700000-0000-4000-8000-000000000010','13700000-0000-4000-8000-000000000010',
  repeat(substr(token,1,1),43),key,600,'https://provider.example/linked',token,repeat('c',64),attempt)->>'claim_id')::uuid;
$$;
create function pg_temp.confirm(who uuid,init uuid,code text) returns jsonb language sql as $$
 select atum.matrix_confirm_app_link(who,'13700000-0000-4000-8000-000000000010',init,code);
$$;

select ok(to_regprocedure('atum.matrix_attach_app_claim(uuid,uuid,text)') is null,'cookie-selected attachment removed');
select ok(to_regprocedure('atum.matrix_confirm_app_link(uuid,uuid,uuid)') is null,'proofless confirmation removed');
select ok(to_regprocedure('atum.matrix_issue_app_link_initiation_v2(uuid,uuid,text,text,text,integer,integer)') is null,'returnless issuance removed');
select ok(not has_function_privilege('authenticated','atum.create_bound_app_claim(uuid,uuid,text,text,integer,text,text,text,text)','execute'),'browser cannot attest provider attempt');
select ok(not has_function_privilege('service_role','atum_private.require_matrix_claim_return()','execute'),'transition invariant is not callable');
select ok(not has_table_privilege('service_role','atum.app_link_initiations','UPDATE'),'caller cannot forge consumed return');
select ok(atum_private.valid_matrix_link_return('http://127.0.0.1:65535/atum/app-link/'||repeat('P',43)),'highest valid loopback port');
select ok(not atum_private.valid_matrix_link_return(uri),'reject ambiguous/foreign loopback: '||uri) from unnest(array[
 'http://localhost:54321/atum/app-link/'||repeat('P',43),
 'http://127.0.0.1:65536/atum/app-link/'||repeat('P',43),
 'http://127.0.0.1:1023/atum/app-link/'||repeat('P',43),
 'http://127.0.0.1:054321/atum/app-link/'||repeat('P',43),
 'http://127.0.0.1.evil:54321/atum/app-link/'||repeat('P',43),
 'http://127.0.0.1:54321/atum/app-link/'||repeat('P',43)||'?code=bad',
 'http://user@127.0.0.1:54321/atum/app-link/'||repeat('P',43)
 ]) uri;

select set_config('test.attacker',pg_temp.start_link('13700000-0000-4000-8000-000000000001',repeat('1',64),repeat('a',64))::text,true);
select set_config('test.victim',pg_temp.start_link('13700000-0000-4000-8000-000000000002',repeat('2',64),repeat('b',64))::text,true);
select set_config('test.claim',pg_temp.claim(repeat('3',64),repeat('a',64),'provider-attested')::text,true);
select is(pg_temp.claim(repeat('3',64),repeat('a',64),'provider-attested')::text,current_setting('test.claim'),'same create attempt replays');
select throws_ok($$select pg_temp.claim(repeat('3',64),repeat('b',64),'provider-attested')$$,'23505','claim_idempotency_conflict','same key cannot change attested attempt even with forged same request digest');

-- A legacy redemption with the same UUID is still a DIFFERENT actor. An
-- unattached v2 claim must never fall back to legacy authorization.
insert into auth.users(id,email,email_confirmed_at) values('13700000-0000-4000-8000-000000000001','binding@test.invalid',now());
select atum.ensure_account_membership('13700000-0000-4000-8000-000000000001',decode(repeat('63',32),'hex'),null,1);
select throws_ok($$select atum.redeem_app_claim(current_setting('test.claim')::uuid,'13700000-0000-4000-8000-000000000001',
 'legacy-bypass',repeat('c',64))$$,'42501','matrix_return_denied','unattached bound claim cannot use legacy redeem');
select is((select count(*)::int from atum.app_installations where app_id='13700000-0000-4000-8000-000000000010'),0,'failed legacy bypass rolls back installation too');

-- Foreign fragment selects its own provider-attested initiation, not the
-- victim browser's pending initiation. No cookie/ID parameter can substitute it.
update atum.app_claims set created_at=created_at-interval '5 seconds' where id=current_setting('test.claim')::uuid;
select is(atum.matrix_attach_app_claim(repeat('3',64),repeat('d',64))->>'initiation_id',current_setting('test.attacker'),'foreign claim cannot attach to victim attempt');
select is((select attached_claim_id from atum.app_link_initiations where id=current_setting('test.victim')::uuid),null::uuid,'victim pending attempt untouched');
select throws_ok($$select pg_temp.confirm('13700000-0000-4000-8000-000000000002',current_setting('test.attacker')::uuid,repeat('d',64))$$,
 '42501','matrix_return_denied','return code cannot cross principal');
select throws_ok($$select pg_temp.confirm('13700000-0000-4000-8000-000000000002',current_setting('test.victim')::uuid,repeat('d',64))$$,
 '42501','matrix_return_denied','foreign return cannot settle victim initiation');

-- Forwarded Connect: the attacker can poll but lacks the code delivered to
-- loopback on the browser's machine. No grant exists from attachment alone.
select is(atum.matrix_app_link_status('13700000-0000-4000-8000-000000000001','13700000-0000-4000-8000-000000000010')->>'step','awaiting_confirmation','polling still works');
select ok(not (atum.matrix_app_link_status('13700000-0000-4000-8000-000000000001','13700000-0000-4000-8000-000000000010')::text ~ 'code|redirect|claim|attempt'),'polling reveals no return proof or claim');
select throws_ok($$select pg_temp.confirm('13700000-0000-4000-8000-000000000001',current_setting('test.attacker')::uuid,null)$$,
 '42501','matrix_return_denied','initiator bearer plus forwarded ticket is insufficient');
select throws_ok($$select pg_temp.confirm('13700000-0000-4000-8000-000000000001',current_setting('test.attacker')::uuid,repeat('e',64))$$,
 '42501','matrix_return_denied','guessed code fails');
select throws_ok($$select atum.matrix_redeem_app_claim(current_setting('test.claim')::uuid,'13700000-0000-4000-8000-000000000001',
 'direct-bypass',repeat('c',64),current_setting('test.attacker')::uuid)$$,'42501','matrix_return_denied','older service redeem cannot bypass code');
select is((select status from atum.app_claims where id=current_setting('test.claim')::uuid),'pending','failed bypass leaves claim unspent');
select is((select count(*)::int from atum.app_installations where app_id='13700000-0000-4000-8000-000000000010'),0,'failed return leaves no installation');
select is((select count(*)::int from atum.app_claim_lifecycle_outbox where claim_id=current_setting('test.claim')::uuid),0,'failed return emits no grant');
select is((select return_consumed_at from atum.app_link_initiations where id=current_setting('test.attacker')::uuid),null::timestamptz,'failure does not consume return');

select pg_temp.claim(repeat('4',64),repeat('a',64),'second-claim');
select is(atum.matrix_attach_app_claim(repeat('4',64),repeat('e',64)),null::jsonb,'first attached claim cannot be replaced');
select is(atum.matrix_attach_app_claim(repeat('3',64),repeat('e',64))->>'initiation_id',current_setting('test.attacker'),'same claim retries issue new return proof');
select throws_ok($$select pg_temp.confirm('13700000-0000-4000-8000-000000000001',current_setting('test.attacker')::uuid,repeat('d',64))$$,
 '42501','matrix_return_denied','old return code invalidated on rotation');
update atum.app_link_initiations set return_issued_at=clock_timestamp()-interval '601 seconds' where id=current_setting('test.attacker')::uuid;
select throws_ok($$select pg_temp.confirm('13700000-0000-4000-8000-000000000001',current_setting('test.attacker')::uuid,repeat('e',64))$$,
 '42501','matrix_return_denied','unconsumed return expires after 600 seconds');
select atum.matrix_attach_app_claim(repeat('3',64),repeat('f',64));
select is(pg_temp.confirm('13700000-0000-4000-8000-000000000001',current_setting('test.attacker')::uuid,repeat('f',64))->>'replay','false','exact native possession and principal settle once');
select is(pg_temp.confirm('13700000-0000-4000-8000-000000000001',current_setting('test.attacker')::uuid,repeat('f',64))->>'replay','true','same proof safely replays receipt');
select is((select count(*)::int from atum.app_claim_lifecycle_outbox where claim_id=current_setting('test.claim')::uuid),1,'exactly one partner grant');
select is(atum.matrix_attach_app_claim(repeat('3',64),repeat('e',64)),null::jsonb,'settled handoff cannot rotate code');

select atum.create_app_claim('13700000-0000-4000-8000-000000000010','13700000-0000-4000-8000-000000000010',
 repeat('V',43),'unbound-v1',600,'https://provider.example/linked',repeat('5',64),repeat('c',64));
select is(atum.matrix_attach_app_claim(repeat('5',64),repeat('d',64)),null::jsonb,'attemptless v1 cannot enter Matrix linking');
select pg_temp.claim(repeat('6',64),repeat('b',64),'victim-real');
select atum.matrix_attach_app_claim(repeat('6',64),repeat('d',64));
select atum.matrix_member_disconnect_app_account('13700000-0000-4000-8000-000000000002','13700000-0000-4000-8000-000000000010');
select throws_ok($$select pg_temp.confirm('13700000-0000-4000-8000-000000000002',current_setting('test.victim')::uuid,repeat('d',64))$$,
 '42501','matrix_return_denied','disconnect wins over an outstanding return');
select * from finish();
rollback;
