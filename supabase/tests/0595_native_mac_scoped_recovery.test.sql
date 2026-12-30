\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

-- CI has full history. The held replay can start from an actual pre-0563 catalogue.
select to_regprocedure('atum.host_native_mac_publish_key(uuid,uuid,text,uuid,uuid,bigint,text,text,uuid,integer)')
  is not null as already_scoped \gset
\if :already_scoped
drop function atum.host_native_mac_publish_key(uuid,uuid,text,uuid,uuid,bigint,text,text,uuid,integer);
drop function atum_private.native_mac_publish_key(uuid,uuid,text,text,uuid,integer);
drop trigger native_mac_device_key_withdraw on atum_private.device_services;
alter table atum_private.device_ssh_agent_keys drop constraint device_ssh_agent_keys_scope,
  drop column device_service_id, drop column enrollment_epoch, add primary key(owner,agent,purpose);
\i :mac_legacy
\endif

do $$ begin
  if not exists(select 1 from pg_roles where rolname='atum_host_bridge') then
    create role atum_host_bridge noinherit;
  end if;
end $$;
-- Allow the fixture runner to exercise the actual bridge role until rollback.
grant atum_host_bridge to current_user;
grant usage on schema atum to atum_host_bridge;
grant execute on function atum.host_native_mac_list(uuid,uuid,text,uuid,uuid,bigint),
  atum.host_native_mac_publish_key(uuid,uuid,text,uuid,uuid,bigint,text),
  atum.host_native_mac_publish_key(uuid,uuid,text,uuid,uuid,bigint,text,text) to atum_host_bridge;
create temp table before_bridge_acl as
  select p.oid from pg_proc p join pg_namespace n on n.oid=p.pronamespace
  where n.nspname='atum' and has_function_privilege('atum_host_bridge',p.oid,'execute');

select set_config('mac.owner_a',atum.matrix_resolve_principal('https://recovery.invalid','RECOVERY-OWNER-A')->>'principal',true);
select set_config('mac.owner_b',atum.matrix_resolve_principal('https://recovery.invalid','RECOVERY-OWNER-B')->>'principal',true);
create function pg_temp.owner(cohort text) returns uuid language sql
as $$ select current_setting('mac.owner_'||cohort)::uuid $$;
create function pg_temp.agent(release text) returns uuid language sql
as $$ select current_setting('mac.agent_'||release)::uuid $$;
select set_config('mac.agent_r70',atum.matrix_assign_agent(pg_temp.owner('a'),'https://recovery.invalid','r70','@r70:recovery.invalid')::text,true);
select gen_random_uuid() as create_request \gset
select atum.matrix_agent_create_begin(pg_temp.owner('a'),:'create_request','Recovery agent')->>'username' as username \gset
select set_config('mac.agent_r71',atum.matrix_agent_create_finish(pg_temp.owner('a'),:'create_request',
  'https://recovery.invalid','r71','@'||:'username'||':recovery.invalid')#>>'{agent,principal}',true);
select set_config('mac.agent_other',atum.matrix_assign_agent(pg_temp.owner('b'),'https://recovery.invalid','other','@other:recovery.invalid')::text,true);

create function pg_temp.host() returns uuid language sql as $$ select '05950000-0000-4000-8000-000000000101'::uuid $$;
create function pg_temp.incarnation() returns uuid language sql as $$ select '05950000-0000-4000-8000-000000000102'::uuid $$;
create function pg_temp.device(n integer) returns uuid language sql
as $$ select ('05950000-0000-4000-8000-'||lpad(n::text,12,'0'))::uuid $$;
create function pg_temp.key(n integer) returns text language sql as $$
  select 'ssh-ed25519 '||encode(decode('0000000b7373682d6564323535313900000020'||repeat(lpad(to_hex(n),2,'0'),32),'hex'),'base64')
$$;

insert into atum_private.cloud_controllers(id,capacity) values(pg_temp.device(111),10);
insert into atum.matrix_executors(id,owner,agent,device,operation_id,state)
select pg_temp.device(n),pg_temp.owner(cohort),pg_temp.agent(release),'recovery-'||release,gen_random_uuid(),'active'
from (values (112,'a','r70'),(113,'a','r71'),(114,'b','other')) v(n,cohort,release);
insert into atum_private.cloud_enrollments(owner,agent,kind,executor,controller,request_id,request_hash,disclosure_version,state,trust)
select owner,agent,'cloud',id,pg_temp.device(111),gen_random_uuid(),repeat('d',64),1,'active','trusted'
from atum.matrix_executors where id in (pg_temp.device(112),pg_temp.device(113),pg_temp.device(114));
insert into atum_private.agent_runtime(agent,owner,runtime,generation,computer,incarnation,image,home_root,credential_binding)
select pg_temp.agent(release),pg_temp.owner(cohort),'hermes',generation,pg_temp.host(),pg_temp.incarnation(),
  'hermes:test-'||release,'/agents/'||release,'opaque'
from (values ('a','r70',51),('a','r71',52),('b','other',75)) v(cohort,release,generation);
select atum.agent_runtime_host_register(pg_temp.host(),pg_temp.incarnation(),repeat('a',64));

-- Cohort A owns two eligible Macs. Cohort B has an enrollment with no terminal scope.
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
 identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
 matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state,
 ssh_host,ssh_user,ssh_host_key,ssh_epoch,ssh_state,ssh_updated_at)
select pg_temp.device(n),pg_temp.owner(cohort),'Mac '||n,'26.6.2',
  k,atum_private.key_id(k),k,atum_private.key_id(k),'@'||cohort||':recovery.invalid', 'MAC'||n,
  'aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',epoch,scopes,array['fixture'],'active',
  'mac-'||repeat(n::text,32)||'.atumplatform.com','NM',pg_temp.key(n),epoch,'active',now()
from (values (1,'a',5,array['terminal']),(2,'a',1,array['terminal']),(3,'b',1,array['files'])) v(n,cohort,epoch,scopes)
cross join lateral (select set_byte(atum_private.p256_spki(
 'MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEn7MS_Ta1NcBesRiLAERvMa8mF_C4HIXDTWMQNKoAG53QotMH0l6fM9PMoM3sLL9Fss8ZWenswDiW5Fod98NpNg'),90,n) k) keys;
insert into atum_private.mac_routes(device,owner,label,tunnel_id,dns_id,state)
select pg_temp.device(n),pg_temp.owner(cohort),repeat(n::text,32),gen_random_uuid(),repeat(n::text,32),'prepared'
from (values (1,'a'),(2,'a'),(3,'b')) v(n,cohort);

create function pg_temp.host_list(cohort text, release text, generation bigint) returns jsonb language sql as $$
  select atum.host_native_mac_list(pg_temp.host(),pg_temp.incarnation(),repeat('a',64),
    pg_temp.owner(cohort),pg_temp.agent(release),generation)
$$;
create function pg_temp.keys(cohort text, device integer, epoch integer, purposes boolean default false) returns jsonb language sql as $$
  select atum.device_ssh_authorized_keys(pg_temp.owner(cohort),
    jsonb_build_object('operation','ssh_authorized_keys','deviceServiceId',pg_temp.device(device),'enrollmentEpoch',epoch)
    || case when purposes then '{"purposes":true}'::jsonb else '{}'::jsonb end)
$$;

select atum.host_native_mac_publish_key(pg_temp.host(),pg_temp.incarnation(),repeat('a',64),pg_temp.owner('a'),pg_temp.agent('r70'),51,pg_temp.key(10));
select atum.host_native_mac_publish_key(pg_temp.host(),pg_temp.incarnation(),repeat('a',64),pg_temp.owner('a'),pg_temp.agent('r71'),52,pg_temp.key(11),'relay');
select atum.host_native_mac_publish_key(pg_temp.host(),pg_temp.incarnation(),repeat('a',64),pg_temp.owner('b'),pg_temp.agent('other'),75,pg_temp.key(12));
create temp table legacy_receipt as select to_jsonb(k) row from atum_private.device_ssh_agent_keys k
  where agent in (pg_temp.agent('r70'),pg_temp.agent('r71'),pg_temp.agent('other'));
select is((select count(*) from legacy_receipt),3::bigint,'both owner cohorts have a populated legacy predecessor');

savepoint cancelled_apply;
\i :mac_up
rollback to cancelled_apply;
select ok(to_regprocedure('atum.host_native_mac_publish_key(uuid,uuid,text,uuid,uuid,bigint,text,text,uuid,integer)') is null,
  'an aborted apply leaves the legacy catalogue intact');

\i :mac_up
create function pg_temp.publish(cohort text, release text, generation bigint, device integer, epoch integer,
  key integer, purpose text default 'shell') returns jsonb language sql as $$
  select atum.host_native_mac_publish_key(pg_temp.host(),pg_temp.incarnation(),repeat('a',64),
    pg_temp.owner(cohort),pg_temp.agent(release),generation,pg_temp.key(key),purpose,pg_temp.device(device),epoch)
$$;
select results_eq(
  $$select to_jsonb(k)-'device_service_id'-'enrollment_epoch' from atum_private.device_ssh_agent_keys k
    where agent in (pg_temp.agent('r70'),pg_temp.agent('r71'),pg_temp.agent('other')) order by 1$$,
  $$select row from legacy_receipt order by 1$$,'forward apply preserves every legacy row byte for byte');
select set_eq(
  $$select p.oid from pg_proc p join pg_namespace n on n.oid=p.pronamespace
    where n.nspname='atum' and has_function_privilege('atum_host_bridge',p.oid,'execute')$$,
  $$select oid from before_bridge_acl union all
    select 'atum.host_native_mac_publish_key(uuid,uuid,text,uuid,uuid,bigint,text,text,uuid,integer)'::regprocedure::oid$$,
  'bridge allowlist gains exactly the scoped publisher');
select ok(not has_function_privilege('authenticated','atum.host_native_mac_publish_key(uuid,uuid,text,uuid,uuid,bigint,text,text,uuid,integer)','execute')
  and not has_function_privilege('anon','atum.host_native_mac_publish_key(uuid,uuid,text,uuid,uuid,bigint,text,text,uuid,integer)','execute')
  and not has_function_privilege('atum_host_bridge','atum.device_ssh_authorized_keys(uuid,jsonb)','execute'),
  'client roles cannot publish and the bridge cannot read Shell key projections');
select is(pg_temp.keys('a',1,5,true),'[]'::jsonb,'legacy shell and relay rows confer no authority on the first Mac');
select is(pg_temp.keys('a',2,1,true),'[]'::jsonb,'legacy rows confer no authority on the second Mac');
select is(pg_temp.keys('b',3,1,true),'[]'::jsonb,'the other owner has no authorized keys');
select throws_ok($$select atum.device_ssh_authorized_keys(pg_temp.owner('a'),'{"operation":"ssh_authorized_keys"}')$$,
  'P0001','matrix_invalid','bare reader is fail-closed');

-- The R71 fixture relies solely on its active personal runtime placement.
insert into atum_private.agent_runtime_placement_hosts(computer,capacity,image,home_root,credential_binding)
values(pg_temp.host(),2,'hermes:test-r71','/agents','opaque') on conflict do nothing;
insert into atum_private.agent_runtime_placements(agent,owner,computer,disclosure_version,state)
values(pg_temp.agent('r71'),pg_temp.owner('a'),pg_temp.host(),1,'active');
delete from atum_private.cloud_enrollments where agent=pg_temp.agent('r71');
select ok(atum_private.agent_runtime_enrolled(pg_temp.owner('a'),pg_temp.agent('r71')),
  'placement-only R71 agent qualifies before scoped publication and readback');

set local role atum_host_bridge;
select jsonb_array_length(jsonb_path_query_array(pg_temp.host_list('a','r70',51),'$.deviceServices[*].nativeSsh')) as r70_routes \gset
select jsonb_array_length(jsonb_path_query_array(pg_temp.host_list('a','r71',52),'$.deviceServices[*].nativeSsh')) as r71_routes \gset
select jsonb_array_length(jsonb_path_query_array(pg_temp.host_list('b','other',75),'$.deviceServices[*].nativeSsh')) as other_routes \gset
select pg_temp.publish('a','r70',51,1,5,20)->>'agentId' as r70_result \gset
select pg_temp.publish('a','r71',52,1,5,21)->>'agentId' as r71_result \gset
reset role;
set local role service_role;
select jsonb_array_length(pg_temp.keys('a',1,5)) as first_read \gset
reset role;
select is(:r70_routes,2,'R70 host binding discovers both eligible routes');
select is(:r71_routes,2,'R71 host binding discovers both eligible routes');
select is(:other_routes,0,'valid other-owner binding discovers zero native SSH routes');
select is(:'r70_result'::uuid,pg_temp.agent('r70'),'R70 binding publishes through the narrow bridge role');
select is(:'r71_result'::uuid,pg_temp.agent('r71'),'R71 binding publishes through the narrow bridge role');
select is(:first_read,2,'the Shell service role reads both guest bindings on Mac 1');
select is(pg_temp.keys('a',2,1),'[]'::jsonb,'Mac 2 cannot see Mac 1 keys');
select throws_ok($$select pg_temp.publish('a','r70',51,2,1,20)$$,'PT409','matrix_conflict','cannot reuse Mac 1 key on Mac 2');
select throws_ok($$select pg_temp.publish('a','r70',51,2,1,10)$$,'PT409','matrix_conflict','cannot replay a legacy key as a scoped key');
select lives_ok($$select pg_temp.publish('a','r70',51,2,1,22)$$,'Mac 2 gets an independent R70 key');
select lives_ok($$select pg_temp.publish('a','r71',52,2,1,23,'relay')$$,'the explicit relay purpose is accepted');
select is(jsonb_array_length(pg_temp.keys('a',2,1)),1,'plain reader omits relay keys');
select is(jsonb_array_length(pg_temp.keys('a',2,1,true)),2,'purpose-aware reader returns both scoped purposes');
select throws_ok($$select pg_temp.publish('a','r70',52,1,5,24)$$,'P0001','runtime_binding_invalid','stale generation cannot publish');
select throws_ok($$select pg_temp.publish('a','other',75,1,5,24)$$,'P0001','runtime_binding_invalid','body owner must match host agent binding');
select throws_ok($$select pg_temp.publish('b','other',75,1,5,24)$$,'P0001','matrix_denied','the other owner cannot publish to Mac 1');
select throws_ok($$select pg_temp.publish('a','r70',51,3,1,24)$$,'P0001','matrix_denied','Mac 3 cannot accept a cross-owner key');
select throws_ok($$select pg_temp.keys('b',1,5)$$,'P0001','matrix_denied','the other owner cannot read Mac 1');
select throws_ok($$select pg_temp.publish('b','other',75,3,1,24)$$,'P0001','matrix_denied','files-only enrollment cannot receive a key');
select throws_ok($$select atum.host_native_mac_publish_key(pg_temp.host(),pg_temp.incarnation(),repeat('a',64),
  pg_temp.owner('a'),pg_temp.agent('r70'),51,pg_temp.key(24))$$,'P0001','matrix_invalid','old bridge publisher cannot add owner-wide authority');

update atum_private.device_services set enrollment_epoch=6,ssh_epoch=6 where device_service_id=pg_temp.device(1);
select throws_ok($$select pg_temp.keys('a',1,5)$$,'P0001','matrix_denied','a rotated Mac denies the former epoch read');
select throws_ok($$select pg_temp.publish('a','r70',51,1,5,24)$$,'P0001','matrix_denied','a rotated Mac denies the former epoch write');
select is(pg_temp.keys('a',1,6),'[]'::jsonb,'new epoch starts with an empty projection');
select lives_ok($$select pg_temp.publish('a','r70',51,1,6,25)$$,'new epoch accepts independent publication');
select atum.device_ssh_revoke(pg_temp.owner('a'),jsonb_build_object('operation','ssh_revoke','deviceServiceId',pg_temp.device(1)));
select throws_ok($$select pg_temp.publish('a','r70',51,1,6,26)$$,'P0001','matrix_denied','revoked SSH route cannot publish');
select is(pg_temp.keys('a',1,6),'[]'::jsonb,'revoked SSH route returns an empty projection for local key withdrawal');
select is(jsonb_array_length(pg_temp.keys('a',2,1,true)),2,'revoking Mac 1 preserves Mac 2');
update atum_private.mac_routes set state='prepared' where device=pg_temp.device(1);
update atum_private.device_services set ssh_state='active' where device_service_id=pg_temp.device(1);
select is(pg_temp.keys('a',1,6),'[]'::jsonb,'same-epoch reenrollment cannot resurrect withdrawn keys');
update atum_private.mac_routes set owner=pg_temp.owner('b') where device=pg_temp.device(1);
select throws_ok($$select pg_temp.publish('a','r70',51,1,6,26)$$,'P0001','matrix_denied','a mismatched route owner cannot authorize publication');
update atum_private.mac_routes set owner=pg_temp.owner('a') where device=pg_temp.device(1);
select lives_ok($$select pg_temp.publish('a','r70',51,1,6,26)$$,'restored route ownership permits a fresh key');
update atum_private.device_services set owner_principal=pg_temp.owner('b') where device_service_id=pg_temp.device(1);
select throws_ok($$select pg_temp.keys('a',1,6)$$,'P0001','matrix_denied','previous device owner cannot read after a binding change');
select is(pg_temp.keys('b',1,6),'[]'::jsonb,'a new device owner cannot inherit previously scoped keys');
update atum_private.device_services set owner_principal=pg_temp.owner('a') where device_service_id=pg_temp.device(1);
select is(pg_temp.keys('a',1,6),'[]'::jsonb,'restoring device ownership cannot resurrect old scoped keys');
update atum_private.agent_runtime set desired='stopped' where agent=pg_temp.agent('r70');
select is(pg_temp.keys('a',2,1),'[]'::jsonb,'a stopped binding cannot authorize its published key');
update atum_private.agent_runtime set desired='running' where agent=pg_temp.agent('r70');

\i :mac_down
select ok(not has_function_privilege('atum_host_bridge','atum.host_native_mac_publish_key(uuid,uuid,text,uuid,uuid,bigint,text,text,uuid,integer)','execute'),
 'rollback closes publication through the bridge');
select ok(not has_function_privilege('service_role','atum.device_ssh_authorized_keys(uuid,jsonb)','execute'),
 'rollback closes the Shell read and keeps the old owner-wide path closed');
select ok(has_function_privilege('atum_host_bridge','atum.host_native_mac_list(uuid,uuid,text,uuid,uuid,bigint)','execute'),
 'rollback preserves the existing bridge list permission');
select is((select count(*) from atum_private.device_ssh_agent_keys where enrollment_epoch is null
  and agent in (pg_temp.agent('r70'),pg_temp.agent('r71'),pg_temp.agent('other'))),3::bigint,'rollback preserves both cohorts of legacy rows');
\i :mac_up
select ok(has_function_privilege('atum_host_bridge','atum.host_native_mac_publish_key(uuid,uuid,text,uuid,uuid,bigint,text,text,uuid,integer)','execute')
 and has_function_privilege('service_role','atum.device_ssh_authorized_keys(uuid,jsonb)','execute'),'forward retry restores the scoped endpoints');
select is(jsonb_array_length(pg_temp.keys('a',2,1,true)),2,'forward retry preserves valid Mac 2 keys');
select is(pg_temp.keys('a',1,6),'[]'::jsonb,'forward retry cannot resurrect the revoked Mac 1 keys');
select * from finish();
rollback;
