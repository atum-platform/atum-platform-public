-- Agent-home 2.4 S1 follow-up: Mac application report and owner projection.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

create function pg_temp.err(p_sql text) returns text language plpgsql as $fn$
declare v_state text; v_message text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_message=message_text;
  return v_state||':'||v_message;
end $fn$;

create temporary sequence application_replay_sequence;
create function pg_temp.meta() returns jsonb language plpgsql as $fn$
declare v_sequence bigint:=nextval('application_replay_sequence');
  v_now bigint:=floor(extract(epoch from clock_timestamp())*1000)::bigint;
begin
  return jsonb_build_object('requestId',gen_random_uuid(),'commandId',gen_random_uuid(),
    'signer','mac_executor','signerKeyId',current_setting('a.signer'),
    'deviceServiceId',current_setting('a.device'),'sequence',v_sequence,'issuedAt',v_now-1000,
    'expiresAt',v_now+60000,'nonce',lpad(v_sequence::text,43,'A'),'signature',repeat('B',86));
end $fn$;

create function pg_temp.choice() returns jsonb language sql as $fn$
  select jsonb_build_object('destination','mac:'||current_setting('a.device'),'deviceServiceId',current_setting('a.device'),
    'source','chatgpt_plan','connectionRef','conn_codexplan00000001','model','gpt-5.6-luna','effort','medium')
$fn$;

create function pg_temp.catalog_input(p_publish uuid,p_key uuid) returns jsonb language sql as $fn$
  select jsonb_build_object('meta',pg_temp.meta(),'publishId',p_publish,'idempotencyKey',p_key,
    'deviceServiceId',current_setting('a.device'),'ownerUserId','@owner:application.test',
    'agentPrincipal',current_setting('a.agent'),'homeId',current_setting('a.home'),'homeEpoch',1,
    'activeMoveId',null,'clientCatalogRevision',1,'contentSha256',repeat('d',64),
    'generatedAtPlatformEstimate',floor(extract(epoch from clock_timestamp())*1000)::bigint,
    'freshUntilPlatform',floor(extract(epoch from clock_timestamp()+interval '1 minute')*1000)::bigint,
    'connections',jsonb_build_array(jsonb_build_object('connectionRef','conn_codexplan00000001',
      'source','chatgpt_plan','providerLabel','ChatGPT','state','available','models',
      jsonb_build_array(jsonb_build_object('model','gpt-5.6-luna','modelLabel','GPT-5.6 Luna',
        'efforts',jsonb_build_array('low','medium','high','max'),'defaultEffort','medium')))))
$fn$;

create function pg_temp.fence() returns jsonb language sql as $fn$
  select jsonb_build_object('ownerUserId','@owner:application.test','agentPrincipal',current_setting('a.agent'),
    'homeId',current_setting('a.home'),'homeEpoch',p.home_epoch,'executorTerm',e.executor_term,
    'leaseId',e.lease_id,'leaseExpiresAtPlatform',floor(extract(epoch from e.lease_expires)*1000)::bigint)
  from atum_private.agent_home_placements p,
    lateral atum_private.agent_home_current_executor(current_setting('a.owner')::uuid,current_setting('a.agent')::uuid) e
  where p.home_id=current_setting('a.home')::uuid
$fn$;

create function pg_temp.report(p_application uuid,p_key uuid,p_status text,p_reason text default null) returns jsonb
language sql as $fn$
  select jsonb_build_object('meta',pg_temp.meta(),'applicationId',p_application,'idempotencyKey',p_key,
    'fence',pg_temp.fence(),'expectedHomeId',current_setting('a.home'),'expectedHomeEpoch',1,
    'expectedActiveMoveId',null,'choiceRevision',1,'catalogRevision',2,'storedChoice',pg_temp.choice(),
    'reportedStatus',case when p_status='applied' then jsonb_build_object('status','applied',
      'appliedAtPlatform',floor(extract(epoch from clock_timestamp())*1000)::bigint,'appliedTurnSequence',13)
      else jsonb_build_object('status','unavailable','reason',p_reason) end)
$fn$;

select set_config('a.owner',atum.matrix_resolve_principal('https://application.test/','OWNER')->>'principal',true);
select set_config('a.agent',atum.matrix_assign_agent(current_setting('a.owner')::uuid,
  'https://application.test/','agent','@agent:application.test')::text,true);
select atum.matrix_human_user_record(current_setting('a.owner')::uuid,'https://application.test/',
  'OWNER','@owner:application.test');
select set_config('a.executor','30300000-0000-4000-8000-000000000001',true);
select set_config('a.device','30300000-0000-4000-8000-000000000002',true);
select set_config('a.begin',atum.matrix_local_executor_begin(current_setting('a.owner')::uuid,
  current_setting('a.executor')::uuid,'enroll',current_setting('a.agent')::uuid,'MAC-APPLICATION')::text,true);
select atum.matrix_executor_finish(current_setting('a.owner')::uuid,current_setting('a.executor')::uuid,
  (current_setting('a.begin')::jsonb->>'operationId')::uuid,'Application',clock_timestamp()+interval '1 hour');
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
  identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
  matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state)
select current_setting('a.device')::uuid,current_setting('a.owner')::uuid,'Mac mini','26.7.0',
  identity_key,atum_private.key_id(identity_key),approval_key,atum_private.key_id(approval_key),
  '@owner:application.test',current_setting('a.begin')::jsonb->>'deviceId',
  'aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,array['terminal'],array['test-controller'],'active'
from (values(decode(repeat('51',91),'hex'),decode(repeat('52',91),'hex'))) keys(identity_key,approval_key);
select set_config('a.signer',(select identity_key_id from atum_private.device_services
  where device_service_id=current_setting('a.device')::uuid),true);
select set_config('a.grant',atum.matrix_executor_lease(current_setting('a.owner')::uuid,
  jsonb_build_object('operation','acquire','executorId',current_setting('a.executor'),'protocol',2))::text,true);
select set_config('a.home',atum.matrix_agent_home_read(current_setting('a.owner')::uuid,
  current_setting('a.agent')::uuid)->>'homeId',true);
insert into atum_private.agent_home_readiness(home_id,location_kind,location_device_service_id,home_epoch,
  received_at_platform,reported_at_local_ms,last_ready_at_platform,reachable,power_state,
  home_accessible,runtime_usable,matrix_intake_working)
select current_setting('a.home')::uuid,'mac',current_setting('a.device')::uuid,1,observed,
  floor(extract(epoch from observed)*1000)::bigint,observed,true,'awake',true,true,true
from (select clock_timestamp() observed) time;

select is(atum.agent_home_catalog_ingest(current_setting('a.owner')::uuid,current_setting('a.agent')::uuid,
  pg_temp.catalog_input('30300000-0000-4000-8000-000000000010','30300000-0000-4000-8000-000000000011'),true)
  ->>'catalogRevision','2','current Mac catalog establishes application revision two');
select set_config('a.choice_write',jsonb_build_object('meta',jsonb_build_object('requestId',gen_random_uuid()),
  'idempotencyKey','30300000-0000-4000-8000-000000000012','agentPrincipal',current_setting('a.agent'),
  'currentHome',jsonb_build_object('kind','mac','deviceServiceId',current_setting('a.device')),
  'expectedHomeId',current_setting('a.home'),'expectedHomeEpoch',1,'expectedActiveMoveId',null,
  'expectedChoiceRevision',0,'choice',pg_temp.choice())::text,true);
select is(atum.agent_home_owner_model_choice_write(current_setting('a.owner')::uuid,current_setting('a.agent')::uuid,
  current_setting('a.choice_write')::jsonb)->>'outcome','applied','current-home choice is persisted before application');

select has_table('atum_private','agent_home_model_applications','0303 creates canonical application readback state');
select is((select count(*)::text from information_schema.role_table_grants where table_schema='atum_private'
  and table_name in ('agent_home_model_applications','agent_home_model_application_requests')
  and grantee in ('anon','authenticated','service_role')),'0','application state has no client or service-role table grants');
select is(atum.agent_home_owner_model_application_read(current_setting('a.owner')::uuid,current_setting('a.agent')::uuid)
  ->>'status','pending','a persisted choice starts pending until the Mac reports at a turn boundary');
select is(atum.agent_home_owner_model_application_read(current_setting('a.owner')::uuid,current_setting('a.agent')::uuid)
  ->>'reason','turn_in_progress','the fresh reachable default uses the closed turn-boundary pending reason');
select is(atum.agent_home_owner_model_application_read(current_setting('a.owner')::uuid,current_setting('a.agent')::uuid)
  ->>'billingSourceChange','forbidden','pending never changes billing source to Atum');

update atum_private.agent_home_readiness set received_at_platform=clock_timestamp(),reachable=false,
  home_accessible=false,runtime_usable=false,matrix_intake_working=false
  where home_id=current_setting('a.home')::uuid;
select is(atum.agent_home_owner_model_application_read(current_setting('a.owner')::uuid,current_setting('a.agent')::uuid)
  ->>'reason','waiting_for_home','an offline Mac projects waiting_for_home');
update atum_private.agent_home_readiness set received_at_platform=observed,last_ready_at_platform=observed,
  reachable=true,home_accessible=true,runtime_usable=true,matrix_intake_working=true
  from (select clock_timestamp() observed) time
  where home_id=current_setting('a.home')::uuid;
update atum_private.agent_home_connection_catalogs set effective_fresh_until_platform=clock_timestamp()-interval '1 second'
  where owner_principal=current_setting('a.owner')::uuid and agent_principal=current_setting('a.agent')::uuid;
select is(atum.agent_home_owner_model_application_read(current_setting('a.owner')::uuid,current_setting('a.agent')::uuid)
  ->>'reason','catalog_refresh_required','a stale catalog projects the platform-only refresh pending reason');
select is(atum.agent_home_catalog_ingest(current_setting('a.owner')::uuid,current_setting('a.agent')::uuid,
  pg_temp.catalog_input('30300000-0000-4000-8000-000000000013','30300000-0000-4000-8000-000000000014'),true)
  ->>'catalogRevision','2','same content refreshes time without changing catalog revision');

select set_config('a.applied_report',pg_temp.report('30300000-0000-4000-8000-000000000020',
  '30300000-0000-4000-8000-000000000021','applied')::text,true);
select set_config('a.applied',atum.agent_home_model_application_report(current_setting('a.owner')::uuid,
  current_setting('a.agent')::uuid,current_setting('a.applied_report')::jsonb,true)::text,true);
select is(current_setting('a.applied')::jsonb->>'status','applied','the exact current-home report becomes owner-visible');
select is(current_setting('a.applied')::jsonb->>'turnDisposition','ready','applied readback is ready');
select is(current_setting('a.applied')::jsonb->>'billingSourceChange','none','applied readback retains the selected Mac source');
select is(current_setting('a.applied')::jsonb->>'appliedTurnSequence','13','application is bound to the reported turn boundary');
select is(atum.agent_home_model_application_report(current_setting('a.owner')::uuid,current_setting('a.agent')::uuid,
  current_setting('a.applied_report')::jsonb,true)->>'status','applied','exact application replay returns the stored projection');
select is((select count(*)::text from atum_private.agent_home_model_application_requests
  where owner_principal=current_setting('a.owner')::uuid),'1','application replay does not create a second request row');
select is(pg_temp.err(format('select atum.agent_home_model_application_report(%L::uuid,%L::uuid,%L::jsonb,true)',
  current_setting('a.owner'),current_setting('a.agent'),
  (current_setting('a.applied_report')::jsonb||jsonb_build_object('catalogRevision',3))::text)),
  'PT409:idempotency_conflict','changed application replay conflicts');
select is(pg_temp.err(format('select atum.agent_home_model_application_report(%L::uuid,%L::uuid,%L::jsonb,true)',
  current_setting('a.owner'),current_setting('a.agent'),
  (pg_temp.report('30300000-0000-4000-8000-000000000022','30300000-0000-4000-8000-000000000023','applied')
    ||jsonb_build_object('choiceRevision',0))::text)),
  'PT409:stale_choice_revision','stale choice application is refused');

select set_config('a.unavailable',atum.agent_home_model_application_report(current_setting('a.owner')::uuid,
  current_setting('a.agent')::uuid,pg_temp.report('30300000-0000-4000-8000-000000000024',
    '30300000-0000-4000-8000-000000000025','unavailable','sign_in_expired'),true)::text,true);
select is(current_setting('a.unavailable')::jsonb->>'status','unavailable','Mac unavailable report is owner-visible');
select is(current_setting('a.unavailable')::jsonb->>'reason','sign_in_expired','unavailable keeps the closed Mac reason');
select is(current_setting('a.unavailable')::jsonb->>'turnDisposition','held','unavailable holds turns');
select is(current_setting('a.unavailable')::jsonb->>'billingSourceChange','forbidden','unavailable forbids paid Atum fallback');
select ok(current_setting('a.unavailable')::jsonb->>'appliedAtPlatform' is null,
  'unavailable never claims an application time');

select * from finish();
rollback;
