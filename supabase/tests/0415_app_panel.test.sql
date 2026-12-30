begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(21);
insert into atum.app_versions(id,app_id,version,runtime_kind,protocol_version,config_digest,status,conformance_status,
 conformance_evidence_digest,conformance_checked_at,approved_at)
select ('41600000-0000-4000-8000-'||lpad(n::text,12,'0'))::uuid,'00000000-0000-4000-8000-000000000002',
 '416.'||n,'internal',2,repeat('1',64),'approved','passed',repeat('2',64),clock_timestamp(),clock_timestamp()
from generate_series(1,3) n;
create temporary table declaration(panel jsonb);
insert into declaration values('{"profile":"atum.app-panel/1","default_page":"library","pages":[{"route_id":"library","glyph":"article"}]}'::jsonb);
select is(atum.register_app_panel('00000000-0000-4000-8000-000000000002','41600000-0000-4000-8000-000000000001',(select panel from declaration)),
 '41600000-0000-4000-8000-000000000001'::uuid,'register approved staged version');
select is(atum.register_app_panel('00000000-0000-4000-8000-000000000002','41600000-0000-4000-8000-000000000001',(select panel from declaration)),
 '41600000-0000-4000-8000-000000000001'::uuid,'exact retry idempotent');
select throws_ok($$select atum.register_app_panel('00000000-0000-4000-8000-000000000002','41600000-0000-4000-8000-000000000001',
 (select panel-'default_page' from declaration))$$,'22023','app_panel_immutable','changing declaration requires new version');
update atum.apps set status='active',active_version_id='41600000-0000-4000-8000-000000000001' where id='00000000-0000-4000-8000-000000000002';
select is(atum.app_panel_declaration('00000000-0000-4000-8000-000000000002')->'panel',(select panel from declaration),'active declaration emitted');
select is(atum.app_panel_declaration('00000000-0000-4000-8000-000000000002')->>'app_version_id','41600000-0000-4000-8000-000000000001','version pin emitted');
update atum.apps set active_version_id='41600000-0000-4000-8000-000000000002' where id='00000000-0000-4000-8000-000000000002';
select is(atum.app_panel_declaration('00000000-0000-4000-8000-000000000002'),null::jsonb,'repin never falls back to historical declaration');
select throws_ok($$select atum.register_app_panel('00000000-0000-4000-8000-000000000002','41600000-0000-4000-8000-000000000002',(select panel from declaration))$$,
 '22023','app_panel_version_already_activated','cannot retrofit an activated version');
select throws_ok($$select atum.register_app_panel('00000000-0000-4000-8000-000000000003','41600000-0000-4000-8000-000000000003',(select panel from declaration))$$,
 '22023','app_panel_version_unavailable','cross-app version refused');
select throws_ok($$select atum.register_app_panel('00000000-0000-4000-8000-000000000002','41600000-0000-4000-8000-000000000003',(select panel||'{"extra":true}' from declaration))$$,
 '22023','app_panel_invalid','unknown producer field refused');
select throws_ok($$select atum.register_app_panel('00000000-0000-4000-8000-000000000002','41600000-0000-4000-8000-000000000003',
 (select jsonb_set(panel,'{pages,0,glyph}','"custom"') from declaration))$$,'22023','app_panel_invalid','bad glyph refused');
select throws_ok($$select atum.register_app_panel('00000000-0000-4000-8000-000000000002','41600000-0000-4000-8000-000000000003',
 (select jsonb_set(panel,'{default_page}','"missing"') from declaration))$$,'22023','app_panel_invalid','default outside pages refused');
select throws_ok($$select atum.register_app_panel('00000000-0000-4000-8000-000000000002','41600000-0000-4000-8000-000000000003',
 (select jsonb_set(panel,'{pages}',(panel->'pages')||(panel->'pages')) from declaration))$$,'22023','app_panel_invalid','duplicate refused');
select throws_ok($$select atum.register_app_panel('00000000-0000-4000-8000-000000000002','41600000-0000-4000-8000-000000000003',
 (select jsonb_set(panel,'{pages,0,tag}','{"vi":"😀","en":"Beta"}') from declaration))$$,'22023','app_panel_invalid','emoji refused');
select ok(not has_function_privilege('authenticated','atum.register_app_panel(uuid,uuid,jsonb)','execute'),'authenticated registration denied');
select ok(not has_function_privilege('anon','atum.app_panel_declaration(uuid)','execute'),'anonymous read denied');
select ok(has_function_privilege('service_role','atum.register_app_panel(uuid,uuid,jsonb)','execute'),'service registration granted');
select ok(not has_table_privilege('service_role','atum.app_panels','INSERT'),'direct write bypass denied');
select throws_ok($$select atum.register_app_panel('00000000-0000-4000-8000-000000000002','41600000-0000-4000-8000-000000000003',
 '{"profile":"atum.app-panel/1","default_page":"chat","pages":[{"route_id":"chat","glyph":"chat-circle"}]}')$$,
 '22023','app_panel_invalid','chat open route cannot be the default');
select throws_ok($$select atum.register_app_panel('00000000-0000-4000-8000-000000000002','41600000-0000-4000-8000-000000000003',
 '{"profile":"atum.app-panel/1","pages":[]}')$$,'22023','app_panel_invalid','empty pages refused');
select throws_ok($$select atum.register_app_panel('00000000-0000-4000-8000-000000000002','41600000-0000-4000-8000-000000000003',
 (select jsonb_set(panel,'{pages,0,tag}','{"vi":"Beta"}') from declaration))$$,'22023','app_panel_invalid','missing locale refused');
select is(atum.register_app_panel('00000000-0000-4000-8000-000000000002','41600000-0000-4000-8000-000000000003',
 (select jsonb_set(panel,'{pages,0,tag}','{"vi":"Alpha α","en":"Beta"}') from declaration)),
 '41600000-0000-4000-8000-000000000003'::uuid,'localized nonemoji tag accepted');
select * from finish();
rollback;
