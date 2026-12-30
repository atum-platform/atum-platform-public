begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql
select set_config('f.device','04270000-0000-4000-8000-00000000f001',true);
select set_config('f.connection','04270000-0000-4000-8000-00000000c001',true);
select set_config('f.start',floor(extract(epoch from clock_timestamp())*1000)::bigint::text,true);
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
  identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,matrix_fingerprint,
  enrollment_epoch,scopes,pinned_controller_keys,state)
select current_setting('f.device')::uuid,current_setting('f.owner')::uuid,'My test Mac','26',
  k,atum_private.key_id(k),k2,atum_private.key_id(k2),'@test:authority.test','FLEET_MAC',repeat('A',43),
  1,array['files'],array[repeat('K',43)],'active'
from (select atum_private.p256_spki('MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEn7MS_Ta1NcBesRiLAERvMa8mF_C4HIXDTWMQNKoAG53QotMH0l6fM9PMoM3sLL9Fss8ZWenswDiW5Fod98NpNg') k,
  atum_private.p256_spki('MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEzQA1jzcQW-YCPTcj-Z8_Jl0nUInMgICzWUqAudHJQ70kwSRyJu8CrB760jBeO10g_h2M4NNBV3kr-Km2RkhBtQ') k2) keys;
insert into atum_private.cloud_controller_signing_keys(key_id,controller,public_key,state)
select atum_private.key_id(k),'16100000-0000-4000-8000-000000000001',k,'active'
from (select decode('302a300506032b6570032100'||repeat('11',32),'hex') k) keys;
create temporary table source_grant as select jsonb_build_object(
  'agentPrincipal',l.agent,'targetDeviceServiceId',current_setting('f.device'),'enrollmentEpoch',1,
  'connectionId',current_setting('f.connection'),'issuedAt',current_setting('f.start')::bigint,
  'expiresAt',current_setting('f.start')::bigint+60000,'invocationId',current_setting('f.invocation'),
  'scopes',jsonb_build_array('files'),'writerEpoch',jsonb_build_object('leaseGeneration',g.generation,
    'leaseTokenHash',atum_private.b64u(extensions.digest(l.token::text,'sha256')))) body,
  (select key_id from atum_private.cloud_controller_signing_keys limit 1) kid
from atum_private.matrix_executor_leases l join atum_private.cloud_lease_generations g on g.agent=l.agent
where l.agent=current_setting('f.agent')::uuid;
grant select on source_grant to service_role;
select atum.agent_source_gates_write(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  jsonb_build_object('profile','atum.agent-source-gates/2','mode','set','requestId',gen_random_uuid(),
    'expectedRevision',0,'gates',atum_private.agent_source_gate_default()));
update atum_private.agent_source_remote_control set enabled=false;
create function pg_temp.fleet(op text,conn text default current_setting('f.connection'),
  started bigint default current_setting('f.start')::bigint,observed bigint default current_setting('f.start')::bigint,
  dev uuid default current_setting('f.device')::uuid) returns jsonb language sql as $$
select atum.cloud_controller_device_fleet('16100000-0000-4000-8000-000000000001',repeat('c',64),
  current_setting('f.executor')::uuid,jsonb_build_object('operation',op,'connectionId',conn,
    'connectionStartedAt',started,'deviceServiceId',dev,'presence',jsonb_build_object('connected',op<>'close','lastSeenAt',observed),
    'sourceProtocol',1,'sources','{"messages":"ready","browser":"needs_permission","location":"off","folders":"ready"}'::jsonb))
$$;
create function pg_temp.auth(rev bigint default null,grant_body jsonb default null) returns jsonb language sql as $$
select atum.cloud_controller_source_authority('16100000-0000-4000-8000-000000000001',repeat('c',64),
  current_setting('f.executor')::uuid,(select kid from source_grant),coalesce(grant_body,(select body from source_grant)),'messages',rev)
$$;
set local role service_role;
select is(pg_temp.fleet('connect')->>'accepted','true','service-role controller publishes authenticated fleet');
select is(atum.device_services_list(current_setting('f.owner')::uuid)#>>'{deviceServices,0,presence,connected}',
  'true','owner list reuses registry presence');
select is(atum.device_services_list(current_setting('f.owner')::uuid)#>>'{deviceServices,0,sources,browser}',
  'needs_permission','source readiness reaches owner');
select is(pg_temp.auth()->>'allowed','false','transport is denied while global remote gate off');
select throws_ok($q$select atum.cloud_controller_source_key('16100000-0000-4000-8000-000000000001',repeat('0',64),
  current_setting('f.executor')::uuid,(select kid from source_grant))$q$,'P0001','matrix_denied','wrong controller credential refused');
select throws_ok($q$select pg_temp.auth(null,(select body||'{"expiresAt":0}'::jsonb from source_grant))$q$,
  'P0001','matrix_denied','expired signed-grant context refused');
reset role;
update atum_private.agent_source_remote_control set enabled=true;
set local role service_role;
select is(pg_temp.auth()->>'allowed','true','current signed-grant context allows start after synthetic activation');
select is(pg_temp.auth(0)->>'allowed','false','revision mismatch denies release');
reset role;
select set_config('f.other',atum.matrix_resolve_principal('https://authority.test/','FLEET_OTHER')->>'principal',true);
set local role service_role;
select is(atum.device_services_list(current_setting('f.other')::uuid)->'deviceServices','[]'::jsonb,'fleet invisible to another owner');
select throws_ok(format('select atum.agent_source_gate_authority_read(%L,%L,%L)',
  current_setting('f.other'),current_setting('f.agent'),'messages'),'P0001','matrix_denied','wrong account principal cannot check agent gates');
select throws_ok($q$select pg_temp.auth(null,(select body||jsonb_build_object('agentPrincipal',current_setting('f.other')) from source_grant))$q$,
  'P0001','matrix_denied','controller grant cannot select another principal');
select atum.agent_source_gates_write(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  jsonb_build_object('profile','atum.agent-source-gates/2','mode','set','requestId',gen_random_uuid(),
    'expectedRevision',1,'gates', '{"google":true,"folders":true,"messages":false,"browser":true,"location":true,"team_spaces":true}'::jsonb));
select is(pg_temp.auth(1)->>'allowed','false','gate revocation denies release at captured revision');
select is(pg_temp.auth()->>'allowed','false','revoked gate denies a new start');
select is(pg_temp.fleet('connect','04270000-0000-4000-8000-00000000c002',current_setting('f.start')::bigint+1,
  current_setting('f.start')::bigint+1)->>'accepted','true','new connection takes over with newer start');
select throws_ok($q$select pg_temp.auth()$q$,'P0001','matrix_denied','superseded connection grant cannot release');
select is(pg_temp.fleet('close',current_setting('f.connection'),current_setting('f.start')::bigint,
  current_setting('f.start')::bigint+2)->>'accepted','false','old close cannot mark newer connection offline');
select is(pg_temp.fleet('refresh',current_setting('f.connection'),current_setting('f.start')::bigint,
  current_setting('f.start')::bigint+3)->>'accepted','false','old heartbeat cannot reclaim ownership');
select is(pg_temp.fleet('connect',current_setting('f.connection'),current_setting('f.start')::bigint,
  current_setting('f.start')::bigint+4)->>'accepted','false','delayed old connect cannot reclaim ownership');
reset role;
update atum_private.device_services set fleet_observed_at=floor(extract(epoch from clock_timestamp())*1000)::bigint-91000;
set local role service_role;
select is(atum.device_services_list(current_setting('f.owner')::uuid)#>>'{deviceServices,0,presence,connected}',
  'false','owner list expires presence after 90 seconds');
select ok(not has_table_privilege('service_role','atum_private.device_services','UPDATE'),'service-role cannot write registry fields directly');
select ok(not has_function_privilege('authenticated','atum.cloud_controller_device_fleet(uuid,text,uuid,jsonb)','EXECUTE'),
  'untrusted API role cannot publish hub facts');
reset role;
update atum_private.device_services set owner_principal=current_setting('f.other')::uuid;
set local role service_role;
select throws_ok($q$select pg_temp.fleet('connect')$q$,'P0001','matrix_denied','controller cannot write another owner fleet row');
select * from finish();
rollback;
