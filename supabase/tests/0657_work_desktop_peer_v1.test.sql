\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(48);

select columns_are('atum_private', 'work_desktop_peer_hosts', array[
  'device_service_id','owner_principal','enrollment_epoch','route_epoch','environment_id','endpoint','expires_at','updated_at'
]);
select col_is_pk('atum_private','work_desktop_peer_hosts','device_service_id','device is the primary key');
select ok((select count(*) = 8 and bool_and(attnotnull) from pg_attribute
  where attrelid = 'atum_private.work_desktop_peer_hosts'::regclass and attnum > 0), 'all fields required');
select ok((select relrowsecurity from pg_class where oid = 'atum_private.work_desktop_peer_hosts'::regclass)
  and not exists (select from pg_policy where polrelid = 'atum_private.work_desktop_peer_hosts'::regclass),
  'RLS enabled without policies');
select has_index('atum_private', 'work_desktop_peer_hosts', 'work_desktop_peer_hosts_owner', array['owner_principal']);
select ok(not has_table_privilege(r, 'atum_private.work_desktop_peer_hosts','SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
  and not has_function_privilege(r,'atum.work_desktop_peer(uuid,jsonb)','EXECUTE'), r || ' has no peer privileges')
from unnest(array['public','anon','authenticated']) r;
select ok(bool_and(has_table_privilege('service_role','atum_private.work_desktop_peer_hosts',p))
  and has_function_privilege('service_role','atum.work_desktop_peer(uuid,jsonb)','EXECUTE'), 'service_role has CRUD and RPC')
from unnest(array['SELECT','INSERT','UPDATE','DELETE']) p;
select ok(bool_and(prosecdef and proconfig @> array['search_path=""']) and count(*) = 2,
  'privileged functions have an empty search path')
from pg_proc where oid in ('atum.work_desktop_peer(uuid,jsonb)'::regprocedure,
  'atum_private.work_desktop_peer_device_cleanup()'::regprocedure);

\set caller '06570000-0000-4000-8000-000000000001'
\set target '06570000-0000-4000-8000-000000000002'
\set foreign_mac '06570000-0000-4000-8000-000000000003'
\set company '06570000-0000-4000-8000-000000000004'
select atum.matrix_resolve_principal('https://auth.atumplatform.com/', 'DesktopPeerA0657')->>'principal' as owner,
       atum.matrix_resolve_principal('https://auth.atumplatform.com/', 'DesktopPeerB0657')->>'principal' as other \gset
insert into atum.principals(id,kind,state) values (:'company','organization','active');

with macs as (
  select id, extensions.gen_random_bytes(91) as identity, extensions.gen_random_bytes(91) as approval
  from unnest(array[:'caller', :'target', :'foreign_mac']::uuid[]) id
)
insert into atum_private.device_services (
  device_service_id, owner_principal, display_name, os_version, identity_key_spki, identity_key_id,
  approval_key_spki, approval_key_id, matrix_user_id, matrix_device_id, matrix_fingerprint,
  enrollment_epoch, scopes, pinned_controller_keys, state
)
select id, case when id = :'foreign_mac' then :'other'::uuid else :'owner'::uuid end, 'Mac', '15.2',
  identity, atum_private.key_id(identity), approval, atum_private.key_id(approval),
  '@mac0657:atumplatform.com', 'MAC' || replace(id::text, '-', ''), repeat('A',43),
  2, array['terminal'], array[repeat('K',43)], 'active' from macs;
insert into atum_private.work_routes(device_service_id,enrollment_epoch,route_epoch,socket_path)
  values (:'target',2,1,'/Users/nm/.atum/w/0123456789ab/g');
insert into atum_private.work_device_liveness(device_service_id,enrollment_epoch,route_epoch,tunnel_state)
  values (:'target',2,1,'online');

select jsonb_build_object('operation','work_desktop_peer_host_set','deviceServiceId',:'target',
  'endpoint','https://mac.atumplatform.com','routeEpoch',1,'environmentId',gen_random_uuid(),
  'expiresAtMs',floor(extract(epoch from clock_timestamp())*1000)::bigint+600000) as ad,
  jsonb_build_object('operation','work_desktop_peers_read','deviceServiceId',:'caller') as directory,
  jsonb_build_object('operation','work_desktop_peer_assertion_mint','deviceServiceId',:'caller',
    'targetDeviceServiceId',:'target') as mint,
  jsonb_build_object('operation','work_desktop_peer_host_clear','deviceServiceId',:'target') as clear_ad \gset

set local role service_role;
select is(atum.work_desktop_peer(:'owner', :'ad')->>'enrollmentEpoch','2','service can advertise');
select is((select owner_principal from atum_private.work_desktop_peer_hosts where device_service_id=:'target'),
  :'owner'::uuid,'owner comes from device registry');
reset role;

-- Test the RLS boundary independently of ACLs. These grants roll back with the fixture.
grant usage on schema atum_private to anon, authenticated;
grant select, insert on atum_private.work_desktop_peer_hosts to anon, authenticated;
set local role anon;
select is((select count(*) from atum_private.work_desktop_peer_hosts),0::bigint,'anon sees no rows');
select throws_ok($$insert into atum_private.work_desktop_peer_hosts values
  (gen_random_uuid(),gen_random_uuid(),1,1,gen_random_uuid(),'https://mac.atumplatform.com',now())$$,
  '42501',null,'anon cannot advertise');
reset role;
set local role authenticated;
select is((select count(*) from atum_private.work_desktop_peer_hosts),0::bigint,'authenticated sees no rows');
select throws_ok($$insert into atum_private.work_desktop_peer_hosts values
  (gen_random_uuid(),gen_random_uuid(),1,1,gen_random_uuid(),'https://mac.atumplatform.com',now())$$,
  '42501',null,'authenticated cannot advertise');
reset role;

select throws_ok(format('update atum_private.work_desktop_peer_hosts set enrollment_epoch=-1 where device_service_id=%L', :'target'),'23514',null,'negative enrollment');
select throws_ok(format('update atum_private.work_desktop_peer_hosts set route_epoch=0 where device_service_id=%L', :'target'),'23514',null,'zero route');
select throws_ok(format('update atum_private.work_desktop_peer_hosts set route_epoch=1000000000 where device_service_id=%L', :'target'),'23514',null,'oversized route');
select throws_ok(format('update atum_private.work_desktop_peer_hosts set endpoint=%L where device_service_id=%L',v,:'target'),'23514',null,'reject ' || v)
from unnest(array['http://x.atumplatform.com','https://a.atumplatform.com/','https://a.atumplatform.com?x',
  'https://a.atumplatform.com#x','https://a b.atumplatform.com','https://atumplatform.com',
  'https://' || repeat('a.',125) || 'trycloudflare.com']) v;

select is(atum.work_desktop_peer(:'owner', :'directory')->>'callerEpoch','2','caller epoch from registry');
select is(atum.work_desktop_peer(:'owner', :'directory')#>>'{peers,0,deviceServiceId}',:'target','self excluded');
select is(atum.work_desktop_peer(:'owner', :'directory')->'peers',
  atum.work_desktop_peer(:'owner', :'mint')->'peers', 'only active same-owner target listed');
select is(atum.work_desktop_peer(:'owner', :'mint')#>>'{peers,0,livenessState}','online','uses Work liveness');
select is(atum.work_desktop_peer(:'owner', :'mint')#>>'{peers,0,host,endpoint}','https://mac.atumplatform.com','current host visible');
select is(atum.work_desktop_peer(:'owner', :'mint'::jsonb || jsonb_build_object('targetDeviceServiceId',:'foreign_mac'))->'peers',
  '[]'::jsonb,'foreign target indistinguishable from unknown');
select is(atum.work_desktop_peer(:'other', :'clear_ad')->>'error','caller_denied','foreign caller cannot clear');
update atum_private.work_desktop_peer_hosts set enrollment_epoch=1 where device_service_id=:'target';
select is(atum.work_desktop_peer(:'owner', :'mint')#>'{peers,0,host}','null'::jsonb,'stale enrollment hidden');
update atum_private.work_desktop_peer_hosts set enrollment_epoch=2,expires_at=now() where device_service_id=:'target';
select is(atum.work_desktop_peer(:'owner', :'directory')#>'{peers,0,host}','null'::jsonb,'expired host hidden');
select is(atum.work_desktop_peer(:'owner', :'ad')->>'ok','true','upsert renews expired advertisement');
update atum_private.work_device_liveness set last_heartbeat_at=now()-interval '6 minutes' where device_service_id=:'target';
select is(atum.work_desktop_peer(:'owner', :'mint')#>>'{peers,0,livenessState}','offline','stale heartbeat offline');
update atum_private.work_device_liveness set tunnel_state='sleeping' where device_service_id=:'target';
select is(atum.work_desktop_peer(:'owner', :'directory')#>>'{peers,0,livenessState}','sleeping','sleeping persists');
select is(atum.work_desktop_peer(:'owner', :'ad'::jsonb || '{"expiresAtMs":9007199254740991}'::jsonb)->>'error',
  'invalid','server also caps TTL');
insert into atum_private.work_phone_company_hosts(device_service_id,company_principal) values (:'target',:'company');
select is(atum.work_desktop_peer(:'owner', :'ad')->>'error','company_host_restricted','company set denied');
select is(atum.work_desktop_peer(:'owner', :'mint')#>'{peers,0,host}','null'::jsonb,'company endpoint hidden');
delete from atum_private.work_phone_company_hosts where device_service_id=:'target';
select is(atum.work_desktop_peer(:'owner', :'clear_ad')->>'cleared','true','clear removes row');
select is(atum.work_desktop_peer(:'owner', :'clear_ad')->>'cleared','false','clear is idempotent');

select atum.work_desktop_peer(:'owner', :'ad');
update atum_private.device_services set enrollment_epoch=enrollment_epoch+1 where device_service_id=:'target';
select is((select count(*) from atum_private.work_desktop_peer_hosts where device_service_id=:'target'),0::bigint,'epoch rotation clears');
select atum.work_desktop_peer(:'owner', :'ad');
update atum_private.device_services set state='revoked',revoked_at=clock_timestamp(),revoke_seq=1 where device_service_id=:'target';
select is((select count(*) from atum_private.work_desktop_peer_hosts where device_service_id=:'target'),0::bigint,'revocation clears');
select is(atum.work_desktop_peer(:'owner', :'ad')->>'error','caller_denied','revoked caller denied');
select is(atum.work_desktop_peer(:'owner', :'mint')->'peers','[]'::jsonb,'revoked target indistinguishable from unknown');
select atum.work_desktop_peer(:'other', :'ad'::jsonb || jsonb_build_object('deviceServiceId',:'foreign_mac'));
-- The unrelated executor key created during enrollment has a RESTRICT FK.
delete from atum_private.agent_home_mac_executor_keys where device_service_id=:'foreign_mac';
delete from atum_private.device_services where device_service_id=:'foreign_mac';
select is((select count(*) from atum_private.work_desktop_peer_hosts where device_service_id=:'foreign_mac'),0::bigint,'device deletion cascades');

select * from finish();
rollback;
