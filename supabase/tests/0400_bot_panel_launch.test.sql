begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
-- 0629: Bot API admission refuses a bot that is neither active nor in acceptance, and the seed
-- rows start in provisioning, so this fixture activates them explicitly. This suite commits, so the
-- prior states are restored before the commit.
create temporary table pre_0629_bot_states as select app_id,state from atum_private.app_bots;
create temporary table pre_0630_bot_identity as select app_id,issuer,mas_user,matrix_user from atum_private.app_bots;
update atum_private.app_bots set state='active'
  where app_id in ('00000000-0000-4000-8000-000000000002','00000000-0000-4000-8000-000000000003');
insert into atum.principals(id,kind,state) values('40000000-0000-4000-8000-000000000001','human','active');
insert into atum.principal_identities(issuer,subject,principal) values('https://mas.test','PANELTEST','40000000-0000-4000-8000-000000000001');
insert into atum.app_versions(id,app_id,version,runtime_kind,protocol_version,config_digest,status,conformance_status,
 conformance_evidence_digest,conformance_checked_at,approved_at)
 values('40000000-0000-4000-8000-000000000010','00000000-0000-4000-8000-000000000002','400.synthetic','internal',2,repeat('1',64),'approved','passed',repeat('2',64),clock_timestamp(),clock_timestamp());
update atum.apps set status='active',active_version_id='40000000-0000-4000-8000-000000000010',launch_policy='linked_only' where id='00000000-0000-4000-8000-000000000002';
select atum.bot_api_app_register('00000000-0000-4000-8000-000000000002');
select atum.bot_api_operator_set_mode('00000000-0000-4000-8000-000000000002','bot_api','panel test');
select atum.configure_app_launch_eligibility('00000000-0000-4000-8000-000000000002',true,'panel synthetic proof',false);
select atum.set_app_launch_endpoint_enabled(atum.register_bot_panel_launch('00000000-0000-4000-8000-000000000002','40000000-0000-4000-8000-000000000010','/atum/launch',array['library'],'https://app.example',true),true);
select atum.register_app_launch_signing_key('panel-key',rtrim(translate(encode(decode(repeat('a3',32),'hex'),'base64'),'+/','-_'),'='));
select atum.bot_api_token_put('00000000-0000-4000-8000-000000000002','PANELT123456',repeat('a',64));
-- The chat path names the person by Matrix user ID; the panel does the same once 0411 is applied (before it, by principal ID).
insert into atum_private.human_matrix_users(principal,issuer,mas_user,matrix_user) values('40000000-0000-4000-8000-000000000001','https://mas.test','PANELTEST','@paneltest:atumplatform.com');
-- 0630: a v2 panel needs the person's current consent to a catalog-listed bot (bound Matrix identity).
update atum_private.app_bots set issuer='https://mas.test',mas_user='MOONBOT0400',matrix_user='@app-moon:atumplatform.com'
  where app_id='00000000-0000-4000-8000-000000000002';
select atum.app_bot_consent('40000000-0000-4000-8000-000000000001','moon',
 (select disclosure_version from atum_private.app_bots where slug='moon'),'en','ios');
create function pg_temp.person_ref() returns text language sql as $$
 select case when to_regprocedure('atum_private.bot_api_person_ref(uuid)') is not null then '@paneltest:atumplatform.com' else '40000000-0000-4000-8000-000000000001' end $$;
create temporary table fixture(k text primary key,v jsonb);
insert into fixture values('status',atum.matrix_bot_panel_status('40000000-0000-4000-8000-000000000001','00000000-0000-4000-8000-000000000002'));
select is(atum.bot_api_pairwise_id('00000000-0000-4000-8000-000000000002','person',pg_temp.person_ref()),
 (atum.bot_api_ingress_admit('00000000-0000-4000-8000-000000000002','client_sync','panel-room','event-one','message','panel-room',
 jsonb_build_object('sender_principal_ref',pg_temp.person_ref(),'timestamp',1793750400,'kind','text','text','hello'))->'update'->'message'->'from'->>'id')::bigint,'allocator matches real webhook ingress');
create function pg_temp.issue(n integer) returns jsonb language sql as $$
 select atum.matrix_issue_app_launch_code_for_version('40000000-0000-4000-8000-000000000001','00000000-0000-4000-8000-000000000002','40000000-0000-4000-8000-000000000010','library',0,lpad(n::text,64,'0'),'https://atum.example','https://app.example') $$;
insert into fixture values('launch',pg_temp.issue(1));
select is((select bot_subject->>'user_id' from atum.app_launch_codes where id=(select (v->>'launch_id')::uuid from fixture where k='launch')),
 atum.bot_api_pairwise_id('00000000-0000-4000-8000-000000000002','person',pg_temp.person_ref())::text,'launch subject equals webhook user');
select is((select payload_utf8::jsonb->>'profile' from atum.app_launch_codes where bot_subject is not null),'atum.app-launch/2','v2 signed payload');
select atum.store_app_launch_signature(id,signing_key_id,payload_utf8,repeat('A',86)) from atum.app_launch_codes where bot_subject is not null;
create function pg_temp.redeem(n integer,idem integer,version uuid default '40000000-0000-4000-8000-000000000010',audience text default 'https://app.example',route text default null) returns jsonb language sql as $$
 select atum.bot_panel_redeem('PANELT123456',repeat('a',64),lpad(n::text,64,'0'),('40000000-0000-4000-8000-'||lpad(idem::text,12,'0'))::uuid,lpad(n::text,64,'0'),version,audience,route) $$;
select is(pg_temp.redeem(1,1,'40000000-0000-4000-8000-000000000001')->>'outcome','invalid','wrong version refused');
select is(pg_temp.redeem(1,1,'40000000-0000-4000-8000-000000000010','https://wrong.example')->>'outcome','invalid','wrong audience refused');
select is(pg_temp.redeem(1,1,'40000000-0000-4000-8000-000000000010','https://app.example','other')->>'outcome','invalid','wrong route refused');
select is(atum.bot_panel_redeem('PANELT123456',repeat('a',64),lpad('1',64,'0'),
 '40000000-0000-4000-8000-000000000001',lpad('1',64,'0'),
 '40000000-0000-4000-8000-000000000010','https://app.example')->>'outcome',
 'redeemed','redeem without route succeeds once');
select is(pg_temp.redeem(1,1)->>'replay','true','identical server retry receives frozen wire');
select is(pg_temp.redeem(1,2)->>'outcome','invalid','second browser redemption refused');
select is(atum.redeem_app_launch_code('00000000-0000-4000-8000-000000000002',lpad('1',64,'0'),'40000000-0000-4000-8000-000000000001',lpad('1',64,'0'))->>'outcome','invalid','legacy credentials cannot redeem v2');
select ok(atum.bot_panel_authorize('PANELT123456',repeat('a',64),(select (v->>'launch_id')::uuid from fixture where k='launch')),'mint activation validates current authority');
insert into fixture values('receipt',(select jsonb_build_object('profile','atum.bot-link-completion/1','attempt_id',v->>'attempt_id',
 'app_version_id','40000000-0000-4000-8000-000000000010','user_id',atum.bot_api_pairwise_id('00000000-0000-4000-8000-000000000002','person',pg_temp.person_ref()),'expected_revision',0,'state','unlinked') from fixture where k='status'));
select throws_ok($$select atum.bot_panel_complete_link('PANELT123456',repeat('a',64),(select v||'{"user_id":1}'::jsonb from fixture where k='receipt'))$$,'22023','bot_api_invalid','completion wrong user refused');
select throws_ok($$select atum.bot_panel_complete_link('PANELT123456',repeat('a',64),(select v||jsonb_build_object('app_version_id','40000000-0000-4000-8000-000000000001') from fixture where k='receipt'))$$,'22023','bot_api_invalid','completion wrong version refused');
select is(atum.bot_panel_complete_link('PANELT123456',repeat('a',64),(select v from fixture where k='receipt'))->>'binding_revision','1','completion advances revision');
select throws_ok($$select atum.bot_panel_complete_link('PANELT123456',repeat('a',64),(select v from fixture where k='receipt'))$$,'22023','bot_api_idempotency_conflict','completion reuse refused');
select is(pg_temp.redeem(1,1)->>'outcome','invalid','unlink invalidates even identical retry');
select ok(not atum.bot_panel_authorize('PANELT123456',repeat('a',64),(select (v->>'launch_id')::uuid from fixture where k='launch')),'unlink race refuses activation');
select is(atum.matrix_bot_panel_read_status('40000000-0000-4000-8000-000000000001','00000000-0000-4000-8000-000000000002')->>'state','unlinked','owner observes committed receipt');
update atum_private.bot_panel_bindings set linked=true,revision=revision+1 where app_id='00000000-0000-4000-8000-000000000002';
insert into fixture values('expired',pg_temp.issue(2));
update atum.app_launch_codes set issued_at=issued_at-interval '61 seconds',expires_at=expires_at-interval '61 seconds' where code_hash=lpad('2',64,'0');
select is(pg_temp.redeem(2,3)->>'outcome','invalid','expired code refused');
select atum.bot_api_token_revoke('00000000-0000-4000-8000-000000000002','PANELT123456');
select throws_ok($$select pg_temp.redeem(1,1)$$,'42501','bot_api_unauthorized','revoked credential refused including replay');
select ok(not has_function_privilege('authenticated','atum.bot_panel_redeem(text,text,text,uuid,text,uuid,text,text)','execute'),'renderer has no redemption authority');
select ok(not has_table_privilege('service_role','atum_private.bot_panel_bindings','update'),'binding authority cannot be directly written by service role');
select atum.bot_api_app_register('00000000-0000-4000-8000-000000000003');
select atum.bot_api_token_put('00000000-0000-4000-8000-000000000003','OTHERB123456',repeat('b',64));
select is(atum.bot_panel_redeem('OTHERB123456',repeat('b',64),lpad('1',64,'0'),'40000000-0000-4000-8000-000000000020',lpad('1',64,'0'),
 '40000000-0000-4000-8000-000000000010','https://app.example','library')->>'outcome','invalid','wrong bot refused');
select is(atum.bot_panel_link_attempt('OTHERB123456',repeat('b',64),atum.bot_api_pairwise_id('00000000-0000-4000-8000-000000000002','person',pg_temp.person_ref())),null::jsonb,'foreign bot cannot discover owner attempt');
select atum.matrix_bot_panel_status('40000000-0000-4000-8000-000000000001','00000000-0000-4000-8000-000000000002');
update atum_private.bot_panel_attempts set expires_at=clock_timestamp()-interval '1 second' where receipt is null;
select throws_ok($$select atum.bot_panel_complete_link('OTHERB123456',repeat('b',64),(select v from fixture where k='receipt'))$$,'22023','bot_api_invalid','foreign bot completion spoof refused');
select atum.bot_api_token_put('00000000-0000-4000-8000-000000000002','RACEKEY12345',repeat('c',64));
select throws_ok($$select atum.bot_panel_complete_link('RACEKEY12345',repeat('c',64),
 (select v||jsonb_build_object('attempt_id',id,'expected_revision',revision) from atum_private.bot_panel_attempts cross join fixture where k='receipt' and receipt is null limit 1))$$,'22023','bot_api_invalid','expired completion refused');
insert into fixture values('race',pg_temp.issue(3));
select atum.store_app_launch_signature(id,signing_key_id,payload_utf8,repeat('A',86)) from atum.app_launch_codes where code_hash=lpad('3',64,'0');
select * from finish();
update atum_private.app_bots b set state=s.state from pre_0629_bot_states s where s.app_id=b.app_id and b.state<>s.state;
update atum_private.app_bots b set issuer=s.issuer,mas_user=s.mas_user,matrix_user=s.matrix_user from pre_0630_bot_identity s
 where s.app_id=b.app_id and b.matrix_user is distinct from s.matrix_user;
commit;
