\set ON_ERROR_STOP on
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
-- 0528 rollback and re-apply (the Work edge provisioner's scan/claim/lease/edge mark, the socket-shape trigger and edge_state). The rollback changes no Work fact,
-- no Mac route and no stored socket path; applying 0528 again restores everything with edge_state back at its default.

select set_config('e.owner',atum.matrix_resolve_principal('https://work.test','O-EDGE-RB')->>'principal',true);
select set_config('e.dev','b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b9d',true);
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,
  matrix_user_id,matrix_device_id,matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state)
select current_setting('e.dev')::uuid,current_setting('e.owner')::uuid,'MacBook Pro','26.6.2',k,atum_private.key_id(k),k,atum_private.key_id(k),'@e:work.test','EDGERB',
  'aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,array['terminal'],array['fixture'],'active'
from (select atum_private.p256_spki('MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEn7MS_Ta1NcBesRiLAERvMa8mF_C4HIXDTWMQNKoAG53QotMH0l6fM9PMoM3sLL9Fss8ZWenswDiW5Fod98NpNg') k) v;
insert into atum_private.mac_routes(device,owner,label,tunnel_id,dns_id,state,environment)
  values (current_setting('e.dev')::uuid,current_setting('e.owner')::uuid,'0123456789abcdef0123456789abcdef','00000000-0000-4000-8000-0000000000f1',repeat('a',32),'prepared','test');
select atum.device_service_work_enroll(current_setting('e.owner')::uuid,jsonb_build_object('operation','work_enroll','deviceServiceId',current_setting('e.dev'),
  'socketPath','/Users/nm/.atum/w/0123456789ab/g','gateId',jsonb_build_object('deviceServiceId',current_setting('e.dev'),'accountId',current_setting('e.owner')::uuid,'routeEpoch',1),
  'workGrant',jsonb_build_object('acceptedAt',floor(extract(epoch from clock_timestamp())*1000)::bigint,'routeEpoch',1)));
update atum_private.work_routes set edge_state='dirty' where device_service_id=current_setting('e.dev')::uuid;

\i :down0528
select ok(to_regprocedure('atum.work_route_scan(text)') is null and to_regprocedure('atum.work_route_claim(uuid,text)') is null
  and to_regprocedure('atum.work_route_lease(uuid,uuid,boolean)') is null and to_regprocedure('atum.work_route_edge_mark(uuid,uuid,text)') is null
  and to_regprocedure('atum_private.work_edge_row(uuid)') is null and to_regprocedure('atum_private.work_socket_valid(text)') is null
  and to_regprocedure('atum_private.work_socket_guard()') is null,'the rollback drops every function 0528 made');
select is((select count(*)::int from information_schema.columns where table_schema='atum_private' and table_name='work_routes' and column_name='edge_state'),0,'and the edge_state column');
select is((select count(*)::int from pg_trigger where tgname='work_routes_socket_guard'),0,'and the socket-shape trigger');
select is((select socket_path from atum_private.work_routes where device_service_id=current_setting('e.dev')::uuid),'/Users/nm/.atum/w/0123456789ab/g','a stored socket path is untouched');
select is((select state from atum_private.mac_routes where device=current_setting('e.dev')::uuid),'prepared','and so is the Mac route');
select is((select grant_epoch from atum_private.work_routes where device_service_id=current_setting('e.dev')::uuid),1,'and so is the Work grant acceptance');

\i :up0528
select ok(to_regprocedure('atum.work_route_scan(text)') is not null and to_regprocedure('atum.work_route_edge_mark(uuid,uuid,text)') is not null,'applying 0528 again restores the functions');
select is((select edge_state from atum_private.work_routes where device_service_id=current_setting('e.dev')::uuid),'none','with edge_state back at its default');
select is(jsonb_array_length(atum.work_route_scan('test')),1,'the qualifying Mac is listed again');
select * from finish();
rollback;
