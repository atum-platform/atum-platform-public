\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
-- 0528: the Work edge provisioner's scan, claim and lease (apps/shell/src/lib/mac-cloudflare.ts, D20). They reuse the Mac route's own
-- fence and lease, so a Work edge write and an SSH route write exclude each other. No Cloudflare id and no secret is stored.

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text; v_detail text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text,v_detail=pg_exception_detail;
  return v_state||':'||v_msg||coalesce(':'||nullif(v_detail,''),'');
end $$;

select set_config('e.owner',atum.matrix_resolve_principal('https://work.test','O-EDGE-1')->>'principal',true);
select set_config('e.dev','b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b1d',true);
select set_config('e.dev2','b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b2e',true);
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,
  matrix_user_id,matrix_device_id,matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state)
select d,current_setting('e.owner')::uuid,'MacBook Pro','26.6.2',k,atum_private.key_id(k),k,atum_private.key_id(k),'@e:work.test','EDGEMAC'||i,
  'aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,array['terminal'],array['fixture'],'active'
from (values
  (current_setting('e.dev')::uuid,1,atum_private.p256_spki('MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEn7MS_Ta1NcBesRiLAERvMa8mF_C4HIXDTWMQNKoAG53QotMH0l6fM9PMoM3sLL9Fss8ZWenswDiW5Fod98NpNg')),
  (current_setting('e.dev2')::uuid,2,atum_private.p256_spki('MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEzQA1jzcQW-YCPTcj-Z8_Jl0nUInMgICzWUqAudHJQ70kwSRyJu8CrB760jBeO10g_h2M4NNBV3kr-Km2RkhBtQ'))
) v(d,i,k);
create function pg_temp.enroll(p_dev text,p_extra jsonb default '{}') returns jsonb language sql as $$
  select atum.device_service_work_enroll(current_setting('e.owner')::uuid,jsonb_build_object('operation','work_enroll','deviceServiceId',p_dev,
    'socketPath','/Users/nm/.atum/w/0123456789ab/g','gateId',jsonb_build_object('deviceServiceId',p_dev,'accountId',current_setting('e.owner')::uuid,'routeEpoch',1))||p_extra) $$;
create function pg_temp.accepted() returns jsonb language sql as $$
  select jsonb_build_object('workGrant',jsonb_build_object('acceptedAt',floor(extract(epoch from clock_timestamp())*1000)::bigint,'routeEpoch',1)) $$;

-- ── Privileges ────────────────────────────────────────────────────────────────────────────────────────────────────────
select ok(has_function_privilege('service_role','atum.work_route_scan(text)','EXECUTE') and has_function_privilege('service_role','atum.work_route_claim(uuid,text)','EXECUTE')
  and has_function_privilege('service_role','atum.work_route_lease(uuid,uuid,boolean)','EXECUTE') and has_function_privilege('service_role','atum.work_route_edge_mark(uuid,uuid,text)','EXECUTE')
  and not has_function_privilege('anon','atum.work_route_edge_mark(uuid,uuid,text)','EXECUTE') and not has_function_privilege('authenticated','atum.work_route_edge_mark(uuid,uuid,text)','EXECUTE')
  and not has_function_privilege('service_role','atum_private.work_socket_guard()','EXECUTE')
  and not has_function_privilege('anon','atum.work_route_scan(text)','EXECUTE') and not has_function_privilege('authenticated','atum.work_route_claim(uuid,text)','EXECUTE')
  and not has_function_privilege('authenticated','atum.work_route_lease(uuid,uuid,boolean)','EXECUTE')
  and not has_function_privilege('service_role','atum_private.work_edge_row(uuid)','EXECUTE'),'only the service composition reaches the Work edge functions; the row builder is internal');
select is(pg_temp.err($$select atum.work_route_scan('BAD ENV')$$),'P0001:matrix_invalid:invalid','an environment must be a lowercase tag');
select is(pg_temp.err($$select atum.work_route_claim(gen_random_uuid(),null)$$),'P0001:matrix_invalid:invalid','a claim names its environment');

-- ── The gate's socket path: the exact shape, refused where it is written ─────────────────────────────────────────────────
select ok(atum_private.work_socket_valid('/Users/nm/.atum/w/0123456789ab/g') and atum_private.work_socket_valid('/Users/nm.smith_2/.atum/w/abcdef012345/g'),'the gate shape is valid');
select ok(not exists(select 1 from unnest(array['/var/run/docker.sock','/var/run/docker.sock/.atum/w/0123456789ab/g','/tmp/atum-work/gate.sock','/Users/nm/.atum/w/g.sock','/Users/nm/.atum/work/gate.sock',
  '/Users/nm/.atum/w/0123456789ab/gate.sock','/Users/nm/.atum/w/0123456789AB/g','/Users/nm/.atum/w/0123456789a/g','/Users/nm/.atum/w/0123456789abc/g','/Users/nm/.atum/w/0123456789ab/g/',
  '/Users/nm/.atum/w/0123456789ab/g/x','/Users/nm/.atum/w/0123456789ab/../g','/Users/../.atum/w/0123456789ab/g','/Users/a..b/.atum/w/0123456789ab/g','/Users//.atum/w/0123456789ab/g',
  '/Users/Shared/.atum/w/0123456789ab/g','/Users/shared/.atum/w/0123456789ab/g','/Users/SHARED/.atum/w/0123456789ab/g','/Users/nm/sub/.atum/w/0123456789ab/g','/private/Users/nm/.atum/w/0123456789ab/g','/Users/-nm/.atum/w/0123456789ab/g',
  '/Users/'||repeat('n',32)||'/.atum/w/0123456789ab/g',E'/Users/nm/.atum/w/0123456789ab/g\n',E'\n/Users/nm/.atum/w/0123456789ab/g','/Users/nm /.atum/w/0123456789ab/g']) p
  where atum_private.work_socket_valid(p)) and not atum_private.work_socket_valid(null),'anything else is not a gate: docker.sock, other prefixes, traversal, doubled slashes, /Users/Shared, wrong hex, a trailing path or newline');
select is(pg_temp.err(format('select pg_temp.enroll(%L)',jsonb_build_object('socketPath','/var/run/docker.sock'))),'P0001:matrix_invalid:invalid','work_enroll refuses a path outside the gate shape');
select is(pg_temp.err(format('select pg_temp.enroll(%L)',jsonb_build_object('socketPath','/Users/nm/.atum/w/0123456789ab/../../../../var/run/docker.sock'))),'P0001:matrix_invalid:invalid','including a traversal');
select is(pg_temp.err(format('select pg_temp.enroll(%L)',jsonb_build_object('socketPath','/Users/Shared/.atum/w/0123456789ab/g'))),'P0001:matrix_invalid:invalid','including the world-writable shared folder');
select is(pg_temp.err(format('select pg_temp.enroll(%L)',jsonb_build_object('socketPath','/Users/shared/.atum/w/0123456789ab/g'))),'P0001:matrix_invalid:invalid','in any letter case (the macOS volume is case-insensitive)');
select ok(atum_private.work_socket_valid('/Users/Sharedx/.atum/w/0123456789ab/g') and atum_private.work_socket_valid('/Users/nm/.atum/w/0123456789ab/g'),'a user whose name merely starts with Shared is a home');
select is((select socket_path from atum_private.work_routes where device_service_id=current_setting('e.dev')::uuid),null,'and the table never stored a refused path');

-- ── Scan: only prepared Macs of this environment that have a Work route row ─────────────────────────────────────────────
select is(atum.work_route_scan('test'),'[]'::jsonb,'no Mac route and no Work route: nothing to do');
insert into atum_private.mac_routes(device,owner,label,tunnel_id,dns_id,state,environment)
  values (current_setting('e.dev')::uuid,current_setting('e.owner')::uuid,'0123456789abcdef0123456789abcdef','00000000-0000-4000-8000-0000000000e1',repeat('a',32),'prepared','test'),
         (current_setting('e.dev2')::uuid,current_setting('e.owner')::uuid,'fedcba9876543210fedcba9876543210','00000000-0000-4000-8000-0000000000e2',repeat('b',32),'prepared','other');
select is(atum.work_route_scan('test'),'[]'::jsonb,'a prepared Mac that never reported for Work is not listed');
select is(atum.work_route_claim(current_setting('e.dev')::uuid,'test'),null::jsonb,'and cannot be claimed');
select pg_temp.enroll(current_setting('e.dev'));
select is(atum.work_route_scan('test'),'[]'::jsonb,'a Mac that reported its socket but has not accepted the Work screen does not qualify and has no tag: not listed');
select pg_temp.enroll(current_setting('e.dev'),pg_temp.accepted());
select is(jsonb_array_length(atum.work_route_scan('test')),1,'the accepted Mac is listed');
select is(pg_temp.err($$update atum_private.work_routes set socket_path='/var/run/docker.sock' where device_service_id=current_setting('e.dev')::uuid$$),'P0001:matrix_invalid:invalid','no other writer can store a path outside the gate shape either (the guard is a trigger on the table)');
select is((select socket_path from atum_private.work_routes where device_service_id=current_setting('e.dev')::uuid),'/Users/nm/.atum/w/0123456789ab/g','and the stored path is unchanged');
select is(atum.work_route_scan('test')->0,jsonb_build_object('device',current_setting('e.dev'),'owner',current_setting('e.owner'),'label','0123456789abcdef0123456789abcdef',
  'tunnel_id','00000000-0000-4000-8000-0000000000e1','environment','test','host','work-0123456789abcdef0123456789abcdef.atumplatform.com',
  'socket_path','/Users/nm/.atum/w/0123456789ab/g','route_epoch',1,'audience_tag',null,'edge_state','none','qualifies',true,'lease_until',atum.work_route_scan('test')->0->'lease_until'),
  'the row carries exactly the derived hostname, the tunnel, the reported socket and epoch, and no secret');
select is(atum.work_route_scan('other'),'[]'::jsonb,'another environment sees only its own routes (its Mac reported nothing yet)');
select pg_temp.enroll(current_setting('e.dev2'),pg_temp.accepted());
select is(jsonb_array_length(atum.work_route_scan('test')),1,'a Mac of another environment is never listed here');
select is(atum.work_route_claim(current_setting('e.dev2')::uuid,'test'),null::jsonb,'and cannot be claimed under this environment');
select is(jsonb_array_length(atum.work_route_scan('other')),1,'its own environment lists it');

-- ── Claim: the route's own fence and lease ───────────────────────────────────────────────────────────────────────────────
select set_config('e.claim',atum.work_route_claim(current_setting('e.dev')::uuid,'test')::text,true);
select ok(current_setting('e.claim')::jsonb ? 'fence' and (current_setting('e.claim')::jsonb->>'qualifies')::boolean and (current_setting('e.claim')::jsonb->>'lease_until')::timestamptz>clock_timestamp(),
  'a claim returns the row, a fresh fence and a live lease');
select is(atum.work_route_claim(current_setting('e.dev')::uuid,'test'),null::jsonb,'a second claim is refused while the lease is live');
select is((select fence::text from atum_private.mac_routes where device=current_setting('e.dev')::uuid),current_setting('e.claim')::jsonb->>'fence','the claim IS the Mac route fence: prepare and cleanup exclude it');
select is(atum.mac_route_cleanup_claim(current_setting('e.dev')::uuid,'test'),null::jsonb,'a cleanup claim answers nothing while the Work claim is live');
select is(atum.work_route_lease(current_setting('e.dev')::uuid,gen_random_uuid()),false,'a stale fence cannot renew');
select is(atum.work_route_lease(current_setting('e.dev')::uuid,(current_setting('e.claim')::jsonb->>'fence')::uuid),true,'the holder renews');
select is(atum.work_route_lease(current_setting('e.dev')::uuid,(current_setting('e.claim')::jsonb->>'fence')::uuid,true),true,'and releases');
select is(atum.work_route_lease(current_setting('e.dev')::uuid,(current_setting('e.claim')::jsonb->>'fence')::uuid),false,'a released claim cannot be renewed');
select is((select state from atum_private.mac_routes where device=current_setting('e.dev')::uuid),'prepared','a release never changes the route state');
select set_config('e.claim2',atum.work_route_claim(current_setting('e.dev')::uuid,'test')::text,true);
select isnt(current_setting('e.claim2')::jsonb->>'fence',current_setting('e.claim')::jsonb->>'fence','a new claim has a new fence');
-- a lapsed lease can be neither renewed nor released
update atum_private.mac_routes set lease_until=clock_timestamp()-interval '1 second' where device=current_setting('e.dev')::uuid;
select is(atum.work_route_lease(current_setting('e.dev')::uuid,(current_setting('e.claim2')::jsonb->>'fence')::uuid),false,'a lapsed lease is gone: the holder must stop');
select is(atum.work_route_lease(current_setting('e.dev')::uuid,(current_setting('e.claim2')::jsonb->>'fence')::uuid,true),false,'and a lapsed holder cannot release over a newer claim');
select isnt(atum.work_route_claim(current_setting('e.dev')::uuid,'test'),null::jsonb,'after the lapse another run may claim');
update atum_private.mac_routes set lease_until=clock_timestamp() where device=current_setting('e.dev')::uuid;

-- ── The tag, edge_state, and a Mac that stops qualifying ─────────────────────────────────────────────────────────────────────
select atum.work_route_provision(current_setting('e.dev')::uuid,repeat('a',64));
select is(atum.work_route_scan('test')->0->>'audience_tag',repeat('a',64),'the recorded tag is listed (write-once is 0523''s rule)');
select is(atum.work_route_scan('test')->0->>'edge_state','none','a Mac whose edge was never marked has edge_state none');
-- the mark: the claim holder only (fence and live lease), prepared route only, a known state only
select set_config('e.claim3',atum.work_route_claim(current_setting('e.dev')::uuid,'test')::text,true);
select is(atum.work_route_edge_mark(current_setting('e.dev')::uuid,gen_random_uuid(),'dirty'),false,'a stale fence cannot mark');
select is(pg_temp.err(format('select atum.work_route_edge_mark(%L,%L,%L)',current_setting('e.dev'),current_setting('e.claim3')::jsonb->>'fence','x')),'P0001:matrix_invalid:invalid','an unknown state is invalid');
select is(atum.work_route_edge_mark(current_setting('e.dev')::uuid,(current_setting('e.claim3')::jsonb->>'fence')::uuid,'dirty'),true,'the holder marks dirty before it writes to Cloudflare');
select is((select edge_state from atum_private.work_routes where device_service_id=current_setting('e.dev')::uuid),'dirty','the mark is stored');
select is(atum.work_route_edge_mark(gen_random_uuid(),gen_random_uuid(),'none'),false,'an unknown device cannot be marked');
-- the half-made edge: key rotated, never tagged-before-rotation shape; the Mac stays in the scan because of the mark, not the tag
update atum_private.device_services set enrollment_epoch=2 where device_service_id=current_setting('e.dev')::uuid;
select is(atum.work_route_scan('test')->0->'qualifies','false'::jsonb,'after a native key rotation the Mac no longer qualifies');
select is(jsonb_array_length(atum.work_route_scan('test')),1,'but it stays listed while its edge is dirty, so the provisioner can withdraw its hostname');
select is(atum.work_route_scan('test')->0->>'edge_state','dirty','with its mark in the row');
select ok(atum_private.work_facts(current_setting('e.dev')::uuid) is null,'and the Work facts are withdrawn the same way');
-- an UNTAGGED half-made edge is reached too (the review's scenario: ingress and DNS written, tag failed, then the epoch rotated)
update atum_private.work_routes set audience_tag=null where device_service_id=current_setting('e.dev')::uuid;
select is(jsonb_array_length(atum.work_route_scan('test')),1,'an untagged Mac with a dirty edge is still listed after the epoch rotated');
select is(atum.work_route_edge_mark(current_setting('e.dev')::uuid,(current_setting('e.claim3')::jsonb->>'fence')::uuid,'none'),true,'withdrawal confirmed: the holder clears the mark');
select is(atum.work_route_scan('test'),'[]'::jsonb,'a withdrawn Mac that does not qualify leaves the scan');
select is(atum.work_route_edge_mark(current_setting('e.dev')::uuid,(current_setting('e.claim3')::jsonb->>'fence')::uuid,'dirty'),true,'(marking again while the claim lives)');
select is(atum.work_route_lease(current_setting('e.dev')::uuid,(current_setting('e.claim3')::jsonb->>'fence')::uuid,true),true,'(release)');
select is(atum.work_route_edge_mark(current_setting('e.dev')::uuid,(current_setting('e.claim3')::jsonb->>'fence')::uuid,'none'),false,'a released or lapsed claim cannot mark');
update atum_private.work_routes set edge_state='none' where device_service_id=current_setting('e.dev')::uuid;
update atum_private.device_services set enrollment_epoch=1 where device_service_id=current_setting('e.dev')::uuid;
select is((atum.work_route_scan('test')->0->>'qualifies')::boolean,true,'enrolling again at the current epoch qualifies it again');
-- a path stored before the shape guard existed can never qualify (the scan is the second gate)
alter table atum_private.work_routes disable trigger work_routes_socket_guard;
update atum_private.work_routes set socket_path='/var/run/docker.sock' where device_service_id=current_setting('e.dev')::uuid;
alter table atum_private.work_routes enable trigger work_routes_socket_guard;
select is(atum.work_route_scan('test'),'[]'::jsonb,'a legacy loosely shaped path does not qualify, and an unmarked Mac is not listed');
update atum_private.work_routes set socket_path='/Users/nm/.atum/w/0123456789ab/g' where device_service_id=current_setting('e.dev')::uuid;

-- ── Revocation: a revoked Mac leaves the scan (cleanup owns it) ─────────────────────────────────────────────────────────
select atum.device_service_revoke(current_setting('e.owner')::uuid,current_setting('e.dev')::uuid);
select is(atum.work_route_scan('test'),'[]'::jsonb,'a revoked Mac is not listed: its route is torn down by the Mac route cleanup');
select is(atum.work_route_claim(current_setting('e.dev')::uuid,'test'),null::jsonb,'and cannot be claimed');
select is((select state from atum_private.mac_routes where device=current_setting('e.dev')::uuid),'teardown_pending','the existing trigger queued its route for cleanup');
select * from finish();
rollback;
