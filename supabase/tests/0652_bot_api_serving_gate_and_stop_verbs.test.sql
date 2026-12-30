-- PG17, self-contained. test-app-promote-native.sh also installs the exact
-- pre-0652 functions in pg_temp for the byte comparisons in this transaction.
-- Runs as a superuser (CI: supabase_admin; see the case list in .github/workflows/ci.yml):
-- it assumes the authority role, which Supabase's migration login cannot SET ROLE to.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\set app '65200000-0000-4000-8000-000000000001'
\set member '65200000-0000-4000-8000-000000000002'
\set mas '65200000-0000-4000-8000-000000000003'
\set op '65200000-0000-4000-8000-000000000004'

select ok(not has_function_privilege(r,'atum.bot_api_app_provision(text,uuid)','execute')
  and not has_function_privilege(r,'atum_private.bot_api_serving(uuid)','execute')
  and not has_function_privilege(r,'atum_private.app_bot_stop(text,uuid,uuid,text,uuid,boolean,text,text,bigint)','execute')
  and not has_function_privilege(r,'atum_private.app_bot_open(text,uuid,uuid,text,uuid,jsonb,bigint,text)','execute')
  and not has_function_privilege(r,'atum_private.app_claim_credential(text,uuid,uuid,text)','execute')
  and has_function_privilege(r,'atum.app_owner_link_states(uuid,uuid,uuid)','execute')=(r='service_role'),
  'bounded grants for '||r) from unnest(array['anon','authenticated','service_role']) r;
select ok(has_function_privilege('service_role',oid,'execute') and not has_function_privilege('anon',oid,'execute')
  and not has_function_privilege('authenticated',oid,'execute'), proname||' service-only')
from pg_proc where pronamespace='atum'::regnamespace and proname in
  ('bot_api_ingress_admit','bot_api_webhook_claim','bot_api_outbound_reserve','bot_api_outbound_claim','bot_api_outbound_lease');

select atum.app_registry_reserve('tap',:'app','pineb9','Pine') as reserved \gset
select throws_ok(format('select atum.bot_api_app_provision(null,%L)',:'app'),'P0001','refused:inactive_provisioning_required','needs enrollment');
select atum.app_bot_enroll('tap',:'app','/specialists/pine.png',repeat('a',64),1,'chat',true) as enrolled \gset
select ok(atum.app_bot_provision('tap','pineb9','https://b9.example','TAP652'),'provisioned paused');
set local role atum_app_registry_authority;
select atum.bot_api_app_provision('tap',:'app') as provisioned \gset
reset role;
select is(:'provisioned'::jsonb->>'mode','bot_api','authority provisions Bot API while disabled');
select is((select authenticated_actor from atum_private.app_registry_actions where app_id=:'app' and action='bot_provision'),
  session_user::text,'original login, not role or operator label');
select ok(not atum_private.bot_api_serving(:'app'),'disabled is closed');
select throws_ok(format($f$select atum.bot_api_webhook_set(%L,1,'https://pine.example/hook','fixture',array['message'])$f$,:'app'),
  '22023','bot_api_webhook_url_denied','no webhook before pin');

-- Three approval generations, two versions, one earlier withdrawal.
select atum.app_registry_document_put('tap',:'app',jsonb_build_object('appId',:'app','specialist',jsonb_build_object('id','pineb9'))::text,null)
  ->>'manifest_digest' as digest \gset
insert into atum.app_versions(id,app_id,version,runtime_kind,runtime_base_url,protocol_version,
  manifest_digest,config_digest,status,conformance_status,conformance_evidence_digest)
select v,:'app','v'||n,'remote','https://pine.example',0,:'digest',repeat('c',64),'approved','passed',repeat('d',64)
from (values(1,:'app'::uuid),(2,gen_random_uuid())) t(n,v);
create temp table approvals as select n,gen_random_uuid() id,gen_random_uuid() op,
  (select id from atum.app_versions where app_id=:'app' and version=case when n=3 then 'v2' else 'v1' end) ver
  from generate_series(1,3) n;
create temp table signed as select n,id,op,jsonb_build_object(
  'profile','atum.app-registration-approval/1','environment','atum-nonprod','project','b9-pgtap',
  'approval_id',id,'generation',n,'supersedes',case when n=2 then (select id from approvals where n=1) end,
  'key_id','reg-test-a','signer','signer@atum.test','origin','operator','slug','pineb9',
  'app_id',:'app','app_version_id',ver,'manifest_digest',:'digest','runtime_kind','remote',
  'runtime_base_url','https://pine.example','protocol_version',0,'config_digest',repeat('c',64),
  'declarations_digest',repeat('b',64),'evidence_digest',repeat('d',64),'review_digest',repeat('e',64),
  'issued_at','2026-12-14T00:00:00Z')::text statement from approvals;
select atum.app_registry_approval_bind('tap',op,statement,repeat('A',86)) as bound from signed where n=1 \gset
select atum.app_registry_approval_withdraw('tap',gen_random_uuid(),(select id from signed where n=1),'retired') as withdrawn \gset
select atum.app_registry_approval_bind('tap',op,statement,repeat('A',86)) as bound from signed where n=2 \gset
select atum.app_registry_approval_bind('tap',op,statement,repeat('A',86)) as bound from signed where n=3 \gset
update atum.apps set active_version_id=id,status='active' where id=:'app';
select ok(not atum_private.bot_api_serving(:'app'),'closed after activation');
select throws_ok(format('select atum.bot_api_app_provision(null,%L)',:'app'),'P0001','refused:inactive_provisioning_required','no active provisioning');
select is(atum.bot_api_webhook_set(:'app',1,'https://pine.example/hook','fixture',array['message'])->>'config_epoch','2','configuration permitted while closed');
select ok(atum.app_bot_set_state('tap','pineb9','acceptance'),'set acceptance');
select ok(atum_private.bot_api_serving(:'app'),'acceptance serves');
select ok(atum.app_bot_set_state('tap','pineb9','active'),'active bot');
select ok(atum_private.bot_api_serving(:'app'),'active serves');

create temporary table cases(label text, call_sql text);
insert into cases values
  ('ingress',format($f$bot_api_ingress_admit(%L,'client_sync','room','event','message','room',
    '{"kind":"text","text":"hello","sender_principal_ref":"sender","timestamp":1792994400}')$f$,:'app')),
  ('reserve',format($f$bot_api_outbound_reserve(%L,%L,777,'room','sendMessage','{"text":"hello"}',repeat('b',64),'one',1)$f$,:'app',:'app')),
  ('webhook',format($f$bot_api_webhook_claim(%L,'worker')$f$,:'app')),
  ('batch',format($f$bot_api_outbound_claim(%L,'worker')$f$,:'app'));
-- Each probe runs in a subtransaction. Roll it back to present the very same
-- queued rows to both definitions. Freeze only the volatile lease deadline.
create function pg_temp.fixed_deadline() returns trigger language plpgsql as $$
begin
  if new.state='leased' then new.lease_expires_at:=transaction_timestamp()+interval '30 seconds'; end if;
  return new;
end $$;
create trigger fixed_deadline before update on atum_private.bot_api_outbound for each row execute function pg_temp.fixed_deadline();
create trigger fixed_deadline before update on atum_private.bot_api_deliveries for each row execute function pg_temp.fixed_deadline();
create function pg_temp.probe(schema_name text, call_sql text) returns bytea language plpgsql as $$
declare result bytea;
begin
  execute format('select jsonb_send(%I.%s)',schema_name,call_sql) into result;
  raise exception sqlstate 'P0652';
exception when sqlstate 'P0652' then return result;
end $$;
do $$ declare stmt text; begin
  for stmt in select call_sql from cases where label in ('ingress','reserve') loop execute 'select atum.'||stmt; end loop;
end $$;
insert into cases select 'single',format($f$bot_api_outbound_lease(%L,%L,'worker')$f$,:'app',id)
  from atum_private.bot_api_outbound where app_id=:'app';
select is((select count(*)::int from cases),5,'five populated transition cases');
-- The native replay captures actual PG17 predecessors before reapplication.
\if :{?b9_compare}
select is(pg_temp.probe('atum',call_sql),pg_temp.probe('pg_temp',call_sql),label||' byte parity') from cases;
\endif
select ok(atum.app_bot_set_state('tap','pineb9','paused'),'paused after queueing');
-- A retry replays the stored result. Use a fresh event to test stopped admission.
select is(atum.bot_api_ingress_admit(:'app','client_sync','room','event','message','room','{}')->>'duplicate',
  'true','paused retry replays the existing admission');
update cases set call_sql=replace(call_sql,'''event''','''new-event''') where label='ingress';
select throws_ok('select atum.'||call_sql,case when label='single' then 'PT409' else '42501' end,
  case when label='single' then 'bot_api_not_reservable' else 'bot_disabled' end,label||' blocked') from cases
  where label in ('single','ingress','reserve');
select is(atum.bot_api_webhook_claim(:'app','worker'),'[]'::jsonb,'paused bot cannot claim a webhook');
select is(atum.bot_api_outbound_claim(:'app','worker'),'[]'::jsonb,'paused bot cannot claim outbound');
select is((select state from atum_private.bot_api_outbound where app_id=:'app'),'reserved','reservation kept');
select is((select state from atum_private.bot_api_deliveries where app_id=:'app'),'pending','delivery kept');
select ok(atum.app_bot_set_state('tap','pineb9','active'),'unpaused');
select atum.bot_api_outbound_claim(:'app','worker')->0 as leased \gset
select ok(atum.app_bot_set_state('tap','pineb9','paused'),'pause during lease');
select is(atum.bot_api_outbound_publish(:'app',:'app',(:'leased'::jsonb->>'outbound_id')::uuid,'worker',1,'confirmed','$published')->>'state',
  'confirmed','already leased sends complete');
-- The pin may move while paused (successor promotion, rollback or re-pin). Resume
-- then restores the recorded state under the new pin. A first-activation transition
-- since the pause means the app may be closed again: only `open` opens it.
select ok(atum.app_bot_set_state('tap','pineb9','active'),'serving before an operator pause');
select atum_private.app_bot_stop('tap',:'app',gen_random_uuid(),'pause',null,false,'incident',null,null) as paused \gset
select is(:'paused'::jsonb#>>'{body,prior_bot_state}','active','pause records the prior bot state');
select ok(not atum_private.bot_api_serving(:'app'),'operator pause stops serving');
update atum.apps set active_version_id=(select ver from approvals where n=3) where id=:'app';
select atum_private.app_bot_stop('tap',:'app',gen_random_uuid(),'resume',null,false,'fixed',null,null) as resumed \gset
select ok(atum_private.bot_api_serving(:'app'),'resume after the pin moved while paused');
select throws_ok(format($f$select atum_private.app_bot_stop('tap',%L,gen_random_uuid(),'resume',null,false,'again',null,null)$f$,:'app'),
  'P0001','refused:not_paused','resume is not repeatable');
select atum_private.app_bot_stop('tap',:'app',gen_random_uuid(),'pause',null,false,'second incident',null,null) as paused \gset
insert into atum_private.app_promotion_records(app_id,kind,operation_id,plan_sha256,body,authenticated_actor)
values(:'app','receipt',gen_random_uuid(),repeat('f',64),'{"transition":"first_activate"}',session_user);
update atum.apps set active_version_id=:'app' where id=:'app';
select throws_ok(format($f$select atum_private.app_bot_stop('tap',%L,gen_random_uuid(),'resume',null,false,'bypass',null,null)$f$,:'app'),
  'P0001','refused:no_prior_pause','a pause before a first activation of another version cannot open it');
select ok(not atum_private.bot_api_serving(:'app'),'still closed');
select atum_private.app_bot_stop('tap',:'app',:'op','revoke',null,false,'terminal','pineb9',0) as receipt \gset
select is(atum_private.app_bot_stop('tap',:'app',:'op','revoke',null,false,'terminal','pineb9',0),:'receipt'::jsonb,'terminal replay returns the exact receipt');
select is((select count(*)::int from atum_private.app_promotion_records where operation_id=:'op' and kind='stop'),1,'one stop');
select is((select count(*)::int from atum_private.app_registration_approval_withdrawals where operation_id=:'op'),2,'both remaining versions withdrawn');
select is((select count(*)::int from atum_private.app_registration_approval_withdrawals join signed on approval_id=signed.id),3,'earlier withdrawal preserved');
select ok(not atum_private.bot_api_serving(:'app'),'revoked');
select throws_ok(format('select atum.bot_api_app_provision(null,%L)',:'app'),'PT409','refused:app_revoked','no reprovision');
select throws_ok($f$select atum.app_registry_approval_bind('tap',op,statement,repeat('A',86)) from signed where n=2$f$,
  'PT409','refused:app_revoked','no bind replay');
select throws_ok(format($f$select atum.app_registry_approval_require_current(gen_random_uuid(),%L,repeat('c',64))$f$,:'app'),
  'PT409','refused:app_revoked','no reactivation');

-- Inactive owner status has the same public shape for member and MAS.
insert into auth.users(id,instance_id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data,created_at,updated_at)
values(:'member','00000000-0000-0000-0000-000000000000','authenticated','authenticated','b9@example.test','',now(),'{}','{}',now(),now());
select atum.ensure_account_membership(:'member',decode(repeat('65',32),'hex'),null,1) as membership \gset
insert into atum.principals(id,kind,state) values(:'mas','human','active');
insert into atum.principal_identities(issuer,subject,principal) values('https://tap.example','TAP652OWNER',:'mas');
select throws_ok(format('select atum.app_owner_link_states(%L,%L)',:'member',:'mas'),'P0001','invalid_target','one lane only');
select is(atum.app_owner_link_states(u,p), '[]'::jsonb,lane||' empty inventory') from
  (values('member',:'member'::uuid,null::uuid),('mas',null,:'mas')) t(lane,u,p);
select is(atum.app_owner_link_states(u,p,:'app'),jsonb_build_array(jsonb_build_object('app_id',:'app','state','never_linked')),
  lane||' inactive status exposes no identity material') from
  (values('member',:'member'::uuid,null::uuid),('mas',null,:'mas')) t(lane,u,p);
-- Settle both lanes via their canonical RPCs in a separate app, then disable,
-- inspect and disconnect. A still-present installation is no proof of a link.
select gen_random_uuid() as linked_app \gset
select atum.app_registry_reserve('tap',:'linked_app','linkb9','Link') as reserved \gset
insert into atum.app_versions(id,app_id,version,runtime_kind,runtime_base_url,protocol_version,
  manifest_digest,config_digest,status,conformance_status,conformance_evidence_digest)
values(:'linked_app',:'linked_app','v1','remote','https://link.example',0,repeat('4',64),repeat('c',64),'approved','passed',repeat('d',64));
update atum.apps set active_version_id=id,status='active' where id=:'linked_app';
select atum.configure_app_launch_eligibility(:'linked_app',true,'test',false) as eligible \gset
select atum.configure_app_launch_policy(:'linked_app','linked_only') as policy \gset
insert into atum.app_claim_return_uris(app_id,app_version_id,return_uri)
values(:'linked_app',:'linked_app','https://link.example/linked');
select atum.create_app_claim(:'linked_app',:'linked_app',repeat('M',43),'b9-member-create',600,
  'https://link.example/linked',repeat('1',64),repeat('2',64))->>'claim_id' as claim \gset
select atum.redeem_app_claim(:'claim',:'member','b9-member-redeem',repeat('3',64)) as redeemed \gset
select atum.matrix_issue_app_link_initiation_v2(:'mas',:'linked_app','desktop',repeat('4',64),repeat('5',64),
  'http://127.0.0.1:54321/atum/app-link/'||repeat('P',43),120,1800)->>'initiation_id' as initiation \gset
select atum.bind_app_link_initiation_v2(repeat('4',64),repeat('5',64),true) as bound \gset
select atum.create_bound_app_claim(:'linked_app',:'linked_app',repeat('N',43),'b9-matrix-create',600,
  'https://link.example/linked',repeat('6',64),repeat('7',64),repeat('5',64)) as claimed \gset
select atum.matrix_attach_app_claim(repeat('6',64),repeat('8',64)) as attached \gset
select atum.matrix_confirm_app_link(:'mas',:'linked_app',:'initiation',repeat('8',64)) as confirmed \gset
update atum.apps set status='disabled',active_version_id=null where id=:'linked_app';
select is(atum.app_owner_link_states(u,p),jsonb_build_array(jsonb_build_object('app_id',:'linked_app','state','linked')),
  lane||' disabled link remains visible') from
  (values('member',:'member'::uuid,null::uuid),('mas',null,:'mas')) t(lane,u,p);
select is(atum.member_disconnect_app_account(:'member',:'linked_app')->>'state','unlinked','member can disconnect');
select is(atum.app_owner_link_states(null,:'mas',:'linked_app')->0->>'state','linked','member disconnect does not affect MAS');
select is(atum.matrix_member_disconnect_app_account(:'mas',:'linked_app')->>'state','unlinked','MAS can disconnect');
select is(atum.app_owner_link_states(u,p,:'linked_app'),jsonb_build_array(jsonb_build_object('app_id',:'linked_app','state','unlinked')),
  lane||' unlinked installation is not connected') from
  (values('member',:'member'::uuid,null::uuid),('mas',null,:'mas')) t(lane,u,p);
select * from finish();
rollback;
