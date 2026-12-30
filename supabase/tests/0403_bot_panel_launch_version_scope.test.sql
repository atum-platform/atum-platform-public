begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
-- Create six historical endpoints through the real registration + enable guards.
-- Enabled rows intentionally remain enabled after repinning, as in production.
insert into atum.principals(id,kind,state) values('40300000-0000-4000-8000-000000000001','human','active');
insert into atum.principal_identities(issuer,subject,principal) values('https://mas.test','COMPATTEST','40300000-0000-4000-8000-000000000001');
-- 0411: panel launch names a person by their recorded Matrix ID, as chat does.
insert into atum_private.human_matrix_users(principal,issuer,mas_user,matrix_user) values('40300000-0000-4000-8000-000000000001','https://mas.test','COMPATTEST','@compattest:atumplatform.com');
do $$ declare v uuid; endpoint uuid; begin
 for n in 1..7 loop
  v:=('40300000-0000-4000-8000-'||lpad(n::text,12,'0'))::uuid;
  insert into atum.app_versions(id,app_id,version,runtime_kind,protocol_version,config_digest,status,conformance_status,
   conformance_evidence_digest,conformance_checked_at,approved_at)
  values(v,'00000000-0000-4000-8000-000000000002','403.'||n,'internal',2,repeat('1',64),'approved','passed',repeat('2',64),clock_timestamp(),clock_timestamp());
  if n<=6 then
   update atum.apps set status='active',active_version_id=v,launch_policy='linked_only' where id='00000000-0000-4000-8000-000000000002';
   endpoint:=atum.register_app_launch_endpoint('00000000-0000-4000-8000-000000000002',v,'/atum/launch',array['library'],
    atum.app_launch_declaration_digest('00000000-0000-4000-8000-000000000002',v,'/atum/launch',array['library']));
   perform atum.set_app_launch_endpoint_enabled(endpoint,n%2=0);
  end if;
 end loop;
end $$;
create temporary table historical as select * from atum.app_launch_endpoints
 where app_id='00000000-0000-4000-8000-000000000002'
 and app_version_id in (select ('40300000-0000-4000-8000-'||lpad(n::text,12,'0'))::uuid from generate_series(1,6) n);
select is((select count(*)::integer from historical),6,'six historical endpoints');
select is((select count(*)::integer from historical where enabled),3,'three stale enabled endpoints');
create temporary table successor as select atum.register_bot_panel_launch('00000000-0000-4000-8000-000000000002',
 '40300000-0000-4000-8000-000000000007','/atum/launch/panel',array['library'],'https://app.example',true) id;
select is((select launch_profile from atum.app_launch_endpoints where id=(select id from successor)),'atum.app-launch/2','only returned endpoint receives v2');
select ok(not (select enabled from atum.app_launch_endpoints where id=(select id from successor)),'registration remains disabled');
select is(atum.app_launch_declaration('00000000-0000-4000-8000-000000000002')->>'profile','atum.app-launch/1','inactive successor registration preserves current declaration');
update atum.apps set active_version_id='40300000-0000-4000-8000-000000000007' where id='00000000-0000-4000-8000-000000000002';
select is(atum.app_launch_declaration('00000000-0000-4000-8000-000000000002'),null::jsonb,'disabled active declaration never leaks a historical row');
select atum.set_app_launch_endpoint_enabled((select id from successor),true);
select is(atum.app_launch_declaration('00000000-0000-4000-8000-000000000002')->>'profile','atum.app-launch/2','reader selects exact active v2 profile');
select is(atum.app_launch_declaration('00000000-0000-4000-8000-000000000002')->'embed','{"profile":"atum.panel/1","chrome":"host"}'::jsonb,'reader selects exact embed');
select atum.bot_api_app_register('00000000-0000-4000-8000-000000000002');
select atum.bot_api_operator_set_mode('00000000-0000-4000-8000-000000000002','bot_api','compat fixture');
select atum.configure_app_launch_eligibility('00000000-0000-4000-8000-000000000002',true,'compat fixture',false);
-- 0630: a v2 panel needs the person's current consent to an admitted, catalog-listed bot.
update atum_private.app_bots set state='active' where app_id='00000000-0000-4000-8000-000000000002';
update atum_private.app_bots set issuer='https://mas.test',mas_user='MOONBOT0403',matrix_user='@app-moon:atumplatform.com'
  where app_id='00000000-0000-4000-8000-000000000002';
select atum.app_bot_consent('40300000-0000-4000-8000-000000000001','moon',
 (select disclosure_version from atum_private.app_bots where slug='moon'),'en','ios');
select atum.register_app_launch_signing_key('compat-key',rtrim(translate(encode(decode(repeat('a3',32),'hex'),'base64'),'+/','-_'),'='));
select atum.matrix_issue_app_launch_code_for_version('40300000-0000-4000-8000-000000000001','00000000-0000-4000-8000-000000000002',
 '40300000-0000-4000-8000-000000000007','library',0,repeat('a',64),'https://atum.example','https://app.example');
select is((select payload_utf8::jsonb->>'profile' from atum.app_launch_codes where code_hash=repeat('a',64)
 and app_id='00000000-0000-4000-8000-000000000002'
 and app_version_id='40300000-0000-4000-8000-000000000007'),'atum.app-launch/2','issuer ignores older first-inserted v1 endpoints');
select is((select payload_utf8::jsonb->>'app_version_id' from atum.app_launch_codes where code_hash=repeat('a',64)
 and app_id='00000000-0000-4000-8000-000000000002'
 and app_version_id='40300000-0000-4000-8000-000000000007'),
 '40300000-0000-4000-8000-000000000007','issuer binds expected active version');
select throws_ok($$select atum.matrix_issue_app_launch_code_for_version('40300000-0000-4000-8000-000000000001','00000000-0000-4000-8000-000000000002',
 '40300000-0000-4000-8000-000000000006','library',0,repeat('b',64),'https://atum.example','https://app.example')$$,
 '42501','matrix_app_version_changed','stale expected version refused');
update atum.apps set active_version_id='40300000-0000-4000-8000-000000000006' where id='00000000-0000-4000-8000-000000000002';
select is(atum.app_launch_declaration('00000000-0000-4000-8000-000000000002')->>'profile','atum.app-launch/1','rollback pin restores historical v1 profile');
select is(atum.app_launch_declaration('00000000-0000-4000-8000-000000000002')->'embed','null'::jsonb,'rollback pin has no embed');
select is(atum.app_launch_declaration('00000000-0000-4000-8000-000000000002')->>'path','/atum/launch','rollback pin retains historical path');
select is((select jsonb_agg(to_jsonb(e) order by id) from atum.app_launch_endpoints e where id in(select id from historical)),
 (select jsonb_agg(to_jsonb(e) order by id) from historical e),'all six historical rows byte-identical including timestamps and enabled flags');
select ok(not has_function_privilege('authenticated','atum.register_bot_panel_launch(uuid,uuid,text,text[],text,boolean)','execute'),'registration stays service-only');
select * from finish();
rollback;
