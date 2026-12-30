begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(38);

select ok(not has_function_privilege('authenticated','atum.matrix_redeem_app_claim(uuid,uuid,text,text,uuid)','execute'),
  'the browser cannot choose a principal');
select ok(has_function_privilege('service_role','atum.matrix_redeem_app_claim(uuid,uuid,text,text,uuid)','execute'),
  'verified MAS service boundary may redeem');
select ok(not has_function_privilege('service_role','atum_private.redeem_app_claim_owned(uuid,uuid,uuid,text,text)','execute'),
  'service cannot bypass initiation through the shared core');
select ok(not has_table_privilege('service_role','atum.app_claims','UPDATE'),
  'service cannot reassign a claim owner');
select ok((select relrowsecurity from pg_class where oid='atum.app_link_initiations'::regclass), 'RLS retained');
select is(atum_private.app_owner_lock_key('identity','13500000-0000-4000-8000-000000000010',null,
  '13500000-0000-4000-8000-000000000001'),hashtextextended('atum.identity.p:13500000-0000-4000-8000-000000000010:13500000-0000-4000-8000-000000000001',0),
  'direct installation and connection mutations share the 0134 principal lock');

insert into atum.principals(id,kind,state) values
 ('13500000-0000-4000-8000-000000000001','human','active'),
 ('13500000-0000-4000-8000-000000000002','human','active');
insert into atum.principal_identities(issuer,subject,principal)
 select 'https://mas.example.test',id::text,id from atum.principals where id::text like '13500000%';
insert into atum.apps(id,slug,display_name,verification_tier)
 values('13500000-0000-4000-8000-000000000010','matrix-cycle','Matrix cycle','unverified');
insert into atum.app_versions(id,app_id,version,runtime_kind,protocol_version,config_digest,status,conformance_status,conformance_evidence_digest)
 values('13500000-0000-4000-8000-000000000011','13500000-0000-4000-8000-000000000010','1.0.0','internal',2,repeat('a',64),'approved','passed',repeat('b',64));
update atum.apps set active_version_id='13500000-0000-4000-8000-000000000011',status='active',launch_policy='linked_only',connection_required=true
 where id='13500000-0000-4000-8000-000000000010';
insert into atum.app_claim_return_uris(app_id,app_version_id,return_uri)
 values('13500000-0000-4000-8000-000000000010','13500000-0000-4000-8000-000000000011','https://moon.example/linked');
select atum.configure_app_launch_eligibility('13500000-0000-4000-8000-000000000010',true,'isolated test',false);
select atum.set_app_launch_endpoint_enabled(atum.register_app_launch_endpoint(
 '13500000-0000-4000-8000-000000000010','13500000-0000-4000-8000-000000000011','/atum/launch',array['chat'],
 atum.app_launch_declaration_digest('13500000-0000-4000-8000-000000000010','13500000-0000-4000-8000-000000000011','/atum/launch',array['chat'])),true);
select atum.register_app_launch_signing_key('matrix-cycle-key',rtrim(translate(encode(decode(repeat('a3',32),'hex'),'base64'),'+/','-_'),'='));
select set_config('test.cycle_auth_count',(select count(*)::text from auth.users),true);
create function pg_temp.connection() returns jsonb language sql as $$
 select atum.matrix_app_connection_state('13500000-0000-4000-8000-000000000001','13500000-0000-4000-8000-000000000010'); $$;
create function pg_temp.redeem(who uuid,init uuid) returns jsonb language sql as $$
 select atum.matrix_redeem_app_claim(current_setting('test.cycle_claim')::uuid,who,'cycle-redeem-key',repeat('3',64),init); $$;
create function pg_temp.launch() returns jsonb language sql as $$
 select atum.matrix_issue_app_launch_code('13500000-0000-4000-8000-000000000001','13500000-0000-4000-8000-000000000010',
 'chat',1,repeat('e',64),'https://atum.example','https://moon.example'); $$;
create function pg_temp.authorized() returns boolean language sql as $$
 select atum.app_launch_session_authorized('13500000-0000-4000-8000-000000000010',current_setting('test.cycle_launch')::uuid); $$;

set local role service_role;
select is(pg_temp.connection()->>'state','never_linked','catalog read does not link');
select atum.configure_app_launch_eligibility('13500000-0000-4000-8000-000000000010',true,'isolated test',true);
select throws_ok($$select atum.matrix_issue_app_link_initiation_v2(
 '13500000-0000-4000-8000-000000000001','13500000-0000-4000-8000-000000000010','desktop',repeat('7',64),repeat('8',64),'http://127.0.0.1:54321/atum/app-link/'||repeat('P',43),120,1800)$$,
 '42501','matrix_app_unavailable','principal cannot start linking a legacy cohort-gated app');
select atum.configure_app_launch_eligibility('13500000-0000-4000-8000-000000000010',true,'isolated test',false);
select set_config('test.cycle_init',(atum.matrix_issue_app_link_initiation_v2(
 '13500000-0000-4000-8000-000000000001','13500000-0000-4000-8000-000000000010','desktop',repeat('7',64),repeat('8',64),'http://127.0.0.1:54321/atum/app-link/'||repeat('P',43),120,1800))->>'initiation_id',true);
select is(atum.bind_app_link_initiation(repeat('7',64)),null::jsonb,'v1 cannot burn or bind a principal ticket');
select is(atum.bind_app_link_initiation_v2(repeat('7',64),repeat('9',64)),null::jsonb,'attempt mismatch cannot bind');
select is(atum.bind_app_link_initiation_v2(repeat('7',64),repeat('8',64))->>'principal','13500000-0000-4000-8000-000000000001','bound ticket retains Matrix owner');
select set_config('test.cycle_claim',(atum.create_bound_app_claim('13500000-0000-4000-8000-000000000010',
 '13500000-0000-4000-8000-000000000011',repeat('M',43),'cycle-create-key',600,'https://moon.example/linked',repeat('1',64),repeat('2',64),repeat('8',64)))->>'claim_id',true);
select ok(atum.matrix_attach_app_claim(repeat('1',64),repeat('4',64)) is not null,
 'browser possession attaches claim before principal consent');
select throws_ok($$select pg_temp.redeem('13500000-0000-4000-8000-000000000001',null)$$,'42501','link_initiation_required','Matrix always requires an initiation');
select throws_ok($$select pg_temp.redeem('13500000-0000-4000-8000-000000000002',current_setting('test.cycle_init')::uuid)$$,
 '42501','link_initiation_account_mismatch','another principal cannot use this initiation');
select atum.configure_app_launch_eligibility('13500000-0000-4000-8000-000000000010',true,'isolated test',true);
select throws_ok($$select pg_temp.redeem('13500000-0000-4000-8000-000000000001',current_setting('test.cycle_init')::uuid)$$,
 '42501','matrix_app_unavailable','eligibility is checked again before claim consumption');
reset role;
select is((select status from atum.app_claims where id=current_setting('test.cycle_claim')::uuid),'pending','denied eligibility leaves the claim unspent');
set local role service_role;
select atum.configure_app_launch_eligibility('13500000-0000-4000-8000-000000000010',true,'isolated test',false);
select is(atum.matrix_confirm_app_link('13500000-0000-4000-8000-000000000001','13500000-0000-4000-8000-000000000010',current_setting('test.cycle_init')::uuid,repeat('4',64))->>'replay','false','first claim links');
select is(atum.matrix_confirm_app_link('13500000-0000-4000-8000-000000000001','13500000-0000-4000-8000-000000000010',current_setting('test.cycle_init')::uuid,repeat('4',64))->>'replay','true','same principal replays without new consent');
select is(pg_temp.connection()->>'readiness','pending','provider receipt is still required');
select throws_ok('select pg_temp.launch()','42501','app_launch_not_linked','launch cannot outrun provider receipt');
reset role;
select is((select count(*)::text from auth.users),current_setting('test.cycle_auth_count'),'no synthetic Auth identity');
select is((select count(*)::integer from atum.app_identity_events where app_id='13500000-0000-4000-8000-000000000010'
 and principal='13500000-0000-4000-8000-000000000001'),3,'all creation/link receipts name the principal');
select throws_ok($$update atum.app_claims set principal='13500000-0000-4000-8000-000000000002'
 where id=current_setting('test.cycle_claim')::uuid$$,'23514','app_connection_owner_immutable','settled claim cannot change owner');
select throws_ok($$update atum.app_link_initiations set principal='13500000-0000-4000-8000-000000000002'
 where id=current_setting('test.cycle_init')::uuid$$,'23514','app_connection_owner_immutable','ticket cannot change owner');
update atum.app_claim_lifecycle_outbox set delivered_at=clock_timestamp() where claim_id=current_setting('test.cycle_claim')::uuid;
select is(pg_temp.connection()->>'readiness','ready','matching receipt makes link ready');
select set_config('test.cycle_launch',pg_temp.launch()->>'launch_id',true);
select is(pg_temp.authorized(),false,'unsigned launch is not a session');
select throws_ok($$update atum.app_launch_codes set principal='13500000-0000-4000-8000-000000000002'
 where id=current_setting('test.cycle_launch')::uuid$$,'23514','app_connection_owner_immutable','launch owner immutable');
select atum.store_app_launch_signature(current_setting('test.cycle_launch')::uuid,'matrix-cycle-key',
 (select payload_utf8 from atum.app_launch_codes where id=current_setting('test.cycle_launch')::uuid),
 rtrim(translate(encode(decode(repeat('a4',64),'hex'),'base64'),E'+/\n','-_'),'='));
select is(atum.redeem_app_launch_code('13500000-0000-4000-8000-000000000010',repeat('e',64),
 '13500000-0000-4000-8000-000000000030',repeat('f',64))->>'outcome','redeemed','same canonical redeem API accepts Matrix launch');
select is(pg_temp.authorized(),true,'current Matrix link authorizes session');
update atum.principals set state='suspended' where id='13500000-0000-4000-8000-000000000001';
select is(pg_temp.authorized(),false,'suspension withdraws authority');
update atum.principals set state='active' where id='13500000-0000-4000-8000-000000000001';
select is(atum.matrix_member_disconnect_app_account('13500000-0000-4000-8000-000000000001','13500000-0000-4000-8000-000000000010')->>'state','unlinked','principal can disconnect');
select is(pg_temp.authorized(),false,'disconnect invalidates live session immediately');
select is(pg_temp.connection()->>'cleanup','pending','local denial does not pretend partner cleanup is done');
select is(atum.redeem_app_launch_code('13500000-0000-4000-8000-000000000010',repeat('e',64),
 '13500000-0000-4000-8000-000000000030',repeat('f',64))->>'outcome','invalid','frozen wire replay does not revive access');
select is(atum.matrix_member_disconnect_app_account('13500000-0000-4000-8000-000000000001','13500000-0000-4000-8000-000000000010')->>'state','unlinked','disconnect is idempotent');
select is((select count(*)::integer from atum.app_claim_lifecycle_outbox where app_id='13500000-0000-4000-8000-000000000010'),2,'one link and one unlink transition');
select is((select max(link_epoch) from atum.app_claim_lifecycle_outbox where app_id='13500000-0000-4000-8000-000000000010'),2,'canonical epoch increments once per transition');
select ok(not exists(select 1 from atum.app_claim_lifecycle_outbox where app_id='13500000-0000-4000-8000-000000000010'
 and payload::text like '%13500000-0000-4000-8000-000000000001%'),'partner lifecycle payload never exposes principal');
select * from finish();
rollback;
