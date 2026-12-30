begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

select ok(to_regprocedure('atum_private.bot_api_webhook_allowed_hosts(uuid)') is not null,
  'the app-version webhook-host projection exists');
select ok(not has_function_privilege('service_role',
  'atum_private.bot_api_webhook_allowed_hosts(uuid)','execute')
  and not has_function_privilege('authenticated',
  'atum_private.bot_api_webhook_allowed_hosts(uuid)','execute'),
  'the projection remains private to the database authority');

-- A fixture-only app proves every decision comes from catalog data, never a compiled app list.
insert into atum.principals(id,kind,state) values
  ('35000000-0000-4000-8000-00000000b001','app','active');
insert into atum.apps(id,slug,display_name,verification_tier,status,disabled_at,disabled_reason)
values('35000000-0000-4000-8000-000000000010','future-widget','Future Widget','verified',
  'disabled',clock_timestamp(),'0350 fixture registration');
insert into atum.app_versions(
  id,app_id,version,runtime_kind,runtime_base_url,protocol_version,config_digest,status,
  conformance_status,conformance_evidence_digest,conformance_checked_at,approved_at
) values(
  '35000000-0000-4000-8000-000000000011','35000000-0000-4000-8000-000000000010',
  '350.synthetic','remote','https://future-widget.atumplatform.com',2,repeat('1',64),
  'approved','passed',repeat('2',64),clock_timestamp(),clock_timestamp()
);
update atum.apps set active_version_id='35000000-0000-4000-8000-000000000011',
  status='active',disabled_at=null,disabled_reason=null
where id='35000000-0000-4000-8000-000000000010';
insert into atum_private.app_bots(
  app_id,slug,principal,issuer,mas_user,matrix_user,handle,display_name,avatar_path,
  avatar_sha256,direct_profile,group_profile,groups_enabled,guest_enabled,
  disclosure_version,open_route,purchase_route,state
) values(
  '35000000-0000-4000-8000-000000000010','future-widget',
  '35000000-0000-4000-8000-00000000b001','https://mas.test','FUTUREWIDGET',
  '@app-future-widget:atumplatform.com','future_widget_bot','Future Widget',
  '/specialists/future-widget.png',repeat('a',64),'atum.turn-memory/1','atum.turn-room/1',
  false,false,1,'chat','chat','active'
);

select is(atum.bot_api_app_register('35000000-0000-4000-8000-000000000010')->>'mode',
  'bot_api','an unknown app slug registers through the generic Bot API authority');
select is(atum_private.bot_api_webhook_allowed_hosts(
  '35000000-0000-4000-8000-000000000010'),array['future-widget.atumplatform.com']::text[],
  'the active app-version runtime origin projects one normalized hostname');
select is(atum.bot_api_webhook_set(
  '35000000-0000-4000-8000-000000000010',1,
  'https://future-widget.atumplatform.com/api/bot/webhook','secret_0350',array['message'],false,8
)->>'config_epoch','2','a declared app origin under atumplatform.com is accepted');

select throws_ok($$select atum.bot_api_webhook_set(
  '35000000-0000-4000-8000-000000000010',2,
  'https://api.atumplatform.com/hook','secret_0350',array['message'],false,8)$$,
  '22023','bot_api_webhook_url_denied','an Atum infrastructure host is refused');
select throws_ok($$select atum.bot_api_webhook_set(
  '35000000-0000-4000-8000-000000000010',2,
  'https://undeclared.atumplatform.com/hook','secret_0350',array['message'],false,8)$$,
  '22023','bot_api_webhook_url_denied','an undeclared platform subdomain is refused');
select throws_ok($$select atum.bot_api_webhook_set(
  '35000000-0000-4000-8000-000000000010',2,
  'https://example.com/hook','secret_0350',array['message'],false,8)$$,
  '22023','bot_api_webhook_url_denied','an undeclared external host is refused at the platform');

select lives_ok($$select atum.bot_api_ingress_admit(
  '35000000-0000-4000-8000-000000000010','client_sync','room-0350','event-0350',
  'message','room-0350',
  '{"sender_principal_ref":"person:0350","timestamp":1792994400,"kind":"text","text":"origin proof"}'::jsonb
)$$,'the generic app creates one webhook delivery');
create temporary table claim_0350 as select
  (atum.bot_api_webhook_claim('35000000-0000-4000-8000-000000000010','host-0350',1)->0) item;
select is((select item->'allowed_hosts' from claim_0350),
  '["future-widget.atumplatform.com"]'::jsonb,
  'the delivery claim carries the explicit per-app host set');
select is((select item->>'endpoint' from claim_0350),
  'https://future-widget.atumplatform.com/api/bot/webhook',
  'the claim endpoint remains byte-identical to the configured URL');

select * from finish();
rollback;
