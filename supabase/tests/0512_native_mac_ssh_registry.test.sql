begin;
-- Frozen 1.3 compatibility profile under configurable 0513 settings.
update atum_private.mac_route_settings set host_prefix='',host_suffix='.mac.atumplatform.com';
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(91);

-- Public halves of the spec/device-service/v1 throwaway test keys (spec/_tools/s1/test-public-keys.json).
select set_config('k.mb_id','MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEn7MS_Ta1NcBesRiLAERvMa8mF_C4HIXDTWMQNKoAG53QotMH0l6fM9PMoM3sLL9Fss8ZWenswDiW5Fod98NpNg',true);
select set_config('k.mb_ap','MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEzQA1jzcQW-YCPTcj-Z8_Jl0nUInMgICzWUqAudHJQ70kwSRyJu8CrB760jBeO10g_h2M4NNBV3kr-Km2RkhBtQ',true);
select set_config('k.mb_ap2','MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAECczTtNUE5QbVLy65I60lyJ_cjDLL4nFQN8I2TH3AI7AiP9IPQTGRRFj3RF77CfWHYrJTX8lXovFbK80Ur6tMHA',true);
select set_config('k.mini_id','MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEQjVU63wiflmWvfQGcrpZ_2nNjK_mwvrtTqbUQ8fVSkTz1_RCyb2FY3zROKJsO5T9yl3liwfz7e1gS9RBa1P7jQ',true);
select set_config('k.mini_ap','MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEmRpzTFmWVhaYPuSty6mKPRcwbM_urMiepxgWvwaDamsDupvmPmJDdrTWQwiQvRq9SIZjZgPCMQzGT2SqrYXECw',true);
select set_config('k.ctrl','MCowBQYDK2VwAyEAnrQg2n17oVay5fm66qtS9evHUu664MYQ6tZNNndIgIY',true);
select set_config('k.ctrl_old','MCowBQYDK2VwAyEAxcpncNPE5GlOJRKpkufgEM-frUUqMADicVfnBVb2Ycg',true);
create function pg_temp.unb64u(t text) returns bytea language sql immutable as $$
  select decode(translate(t,'-_','+/')||repeat('=',(4-length(t)%4)%4),'base64') $$;
create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text; v_detail text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text,v_detail=pg_exception_detail;
  return v_state||':'||v_msg||coalesce(':'||nullif(v_detail,''),'');
end $$;

select ok(not has_table_privilege('service_role','atum_private.device_services','SELECT')
  and not has_table_privilege('service_role','atum_private.cloud_controller_signing_keys','SELECT')
  and has_function_privilege('service_role','atum.device_service_enroll(uuid,jsonb,boolean)','EXECUTE')
  and not has_function_privilege('anon','atum.cloud_controller_keys()','EXECUTE')
  and not has_function_privilege('authenticated','atum.device_service_enroll(uuid,jsonb,boolean)','EXECUTE'),
  'the registry is private; only the service composition calls it');
select is(atum_private.key_id(pg_temp.unb64u(current_setting('k.mb_id'))),'rffnGV1sIeV_YF241ah2Rtdt62T-8NUOYu99JYRAF1Y',
  'a key ID is b64u(sha256(SPKI DER)), as the contract''s fixtures compute it');
select is(atum_private.key_id(pg_temp.unb64u(current_setting('k.ctrl'))),'plJGzaJ5hHeUynWfTlm_C9mDvu1-KPgOm21oBLYWsxg','the controller key ID matches the pack');
select is(atum_private.b64u(atum_private.p256_spki(current_setting('k.mb_id'))),current_setting('k.mb_id'),'a P-256 SPKI round-trips through the registry encoding');
select is(atum_private.p256_spki(current_setting('k.ctrl')),null,'an Ed25519 key is not a device key');

-- ── Controller keys ─────────────────────────────────────────────────────────────────
insert into atum_private.cloud_controllers(id) values('18000000-0000-4000-8000-0000000000c1');
insert into atum_private.cloud_controller_credentials(controller,digest) values('18000000-0000-4000-8000-0000000000c1',repeat('d',64));
insert into atum_private.cloud_controller_signing_keys(key_id,controller,public_key,state,created_at,retired_at)
  values(atum_private.key_id(pg_temp.unb64u(current_setting('k.ctrl_old'))),'18000000-0000-4000-8000-0000000000c1',
    pg_temp.unb64u(current_setting('k.ctrl_old')),'retired','2026-09-20T00:00:00Z','2026-09-29T00:00:00Z');
insert into atum_private.cloud_controller_signing_keys(key_id,controller,public_key,state,created_at)
  values(atum_private.key_id(pg_temp.unb64u(current_setting('k.ctrl'))),'18000000-0000-4000-8000-0000000000c1',pg_temp.unb64u(current_setting('k.ctrl')),'active','2026-09-30T00:00:00Z');
select throws_ok($$insert into atum_private.cloud_controller_signing_keys(key_id,controller,public_key,state)
  values('plJGzaJ5hHeUynWfTlm_C9mDvu1-KPgOm21oBLYWsxg','18000000-0000-4000-8000-0000000000c1',pg_temp.unb64u(current_setting('k.ctrl_old')),'active')$$,
  '23514',null,'a controller key ID must be the digest of its public key');
select is(atum.cloud_controller_keys(),jsonb_build_object('keys',jsonb_build_array(
  jsonb_build_object('kid','plJGzaJ5hHeUynWfTlm_C9mDvu1-KPgOm21oBLYWsxg','alg','Ed25519','publicKey',current_setting('k.ctrl'),'state','active','createdAt',1790726400000),
  jsonb_build_object('kid','RGdOSj7BNDtcgXzRmuIZWYpe9Sp0X5k2O_t2pVwrWKc','alg','Ed25519','publicKey',current_setting('k.ctrl_old'),'state','retired','createdAt',1789862400000))),
  'the public list is the controller_keys.response shape, active first');

-- ── Enrollment ──────────────────────────────────────────────────────────────────────
select set_config('t.owner',(atum.matrix_resolve_principal('https://devices.test/','owner')->>'principal'),true);
select set_config('t.other',(atum.matrix_resolve_principal('https://devices.test/','other')->>'principal'),true);
create function pg_temp.body(p_epoch int,p_approval text,p_device text,p_extra jsonb default '{}') returns jsonb language sql as $$
  select jsonb_build_object('deviceServiceId','b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b1c','displayName','MacBook Pro','platform','macos','osVersion','26.6.2',
    'identityKey',current_setting('k.mb_id'),'approvalKey',p_approval,
    'matrix',jsonb_build_object('userId','@owner-3f9a1c7e5b2d:atumplatform.com','deviceId',p_device,'fingerprint','aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho'),
    'enrollmentEpoch',p_epoch,'scopes',jsonb_build_array('terminal','files','computer','send_file'),
    'controllerKeys',jsonb_build_array('plJGzaJ5hHeUynWfTlm_C9mDvu1-KPgOm21oBLYWsxg'),'issuedAt',1791014400000)||p_extra $$;
select is(pg_temp.err(format('select atum.device_service_enroll(%L,%L,false)',current_setting('t.owner'),pg_temp.body(2,current_setting('k.mb_ap'),'MACBOOKQ7ZK'))),
  'P0001:matrix_denied:rotation_unauthorized','a first enrollment must be epoch 1');
select is(pg_temp.err(format('select atum.device_service_enroll(%L,%L,false)',current_setting('t.owner'),
  pg_temp.body(1,current_setting('k.mb_ap'),'MACBOOKQ7ZK','{"controllerKeys":["hJ0QWm1qXlBPd7wKeJxEvlKvPvXK6K2VwF4p9zN0n8s"]}'))),
  'P0001:matrix_invalid:unknown_controller_key','every pinned controller key must be an active registered key');
select is(pg_temp.err(format('select atum.device_service_enroll(%L,%L,false)',current_setting('t.owner'),
  pg_temp.body(1,current_setting('k.mb_ap'),'MACBOOKQ7ZK','{"controllerKeys":["RGdOSj7BNDtcgXzRmuIZWYpe9Sp0X5k2O_t2pVwrWKc"]}'))),
  'P0001:matrix_invalid:unknown_controller_key','a retired controller key cannot be pinned');
select is(pg_temp.err(format('select atum.device_service_enroll(%L,%L,false)',current_setting('t.owner'),pg_temp.body(1,current_setting('k.ctrl'),'MACBOOKQ7ZK'))),
  'P0001:matrix_invalid:invalid','an approval key must be a P-256 SPKI');
select is(pg_temp.err(format('select atum.device_service_enroll(%L,%L,false)',current_setting('t.owner'),pg_temp.body(1,current_setting('k.mb_id'),'MACBOOKQ7ZK'))),
  'P0001:matrix_invalid:invalid','the identity and approval keys must differ');
select is(pg_temp.err(format('select atum.device_service_enroll(%L,%L,false)',current_setting('t.owner'),pg_temp.body(1,current_setting('k.mb_ap'),'MACBOOKQ7ZK')-'matrix')),
  'P0001:matrix_invalid:invalid','a body without its Matrix binding is invalid');
select is(pg_temp.err(format('select atum.device_service_enroll(%L,%L,false)',current_setting('t.owner'),pg_temp.body(1,current_setting('k.mb_ap'),'MACBOOKQ7ZK','{"ownerPrincipal":"x"}'))),
  'P0001:matrix_invalid:invalid','an unknown field is invalid');
select is(pg_temp.err(format('select atum.device_service_enroll(%L,%L,false)',current_setting('t.owner'),pg_temp.body(1,current_setting('k.mb_ap'),'MACBOOKQ7ZK','{"scopes":["terminal","terminal"]}'))),
  'P0001:matrix_invalid:invalid','scopes are unique');
create temporary table first on commit drop as
  select atum.device_service_enroll(current_setting('t.owner')::uuid,pg_temp.body(1,current_setting('k.mb_ap'),'MACBOOKQ7ZK'),false) r;
select is((select r->>'outcome' from first),'enrolled','a first enrollment at epoch 1 enrolls');
select is((select (r->'record')-'createdAt' from first),jsonb_build_object('deviceServiceId','b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b1c','displayName','MacBook Pro',
  'platform','macos','identityKeyId','rffnGV1sIeV_YF241ah2Rtdt62T-8NUOYu99JYRAF1Y','approvalKeyId','T9UfgAYiILq7nfB8dC1810vqnCVv2rzsr5U5G40TeiQ',
  'matrix',jsonb_build_object('deviceId','MACBOOKQ7ZK','fingerprint','aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho'),'enrollmentEpoch',1,
  'scopes',jsonb_build_array('terminal','files','computer','send_file'),'pinnedControllerKeys',jsonb_build_array('plJGzaJ5hHeUynWfTlm_C9mDvu1-KPgOm21oBLYWsxg'),
  'state','active','revokeSeq',0,'rotatedAt',null,'revokedAt',null),'the record is the device_service_record shape, with no key material');
select is(atum.device_service_enroll(current_setting('t.owner')::uuid,pg_temp.body(1,current_setting('k.mb_ap'),'MACBOOKQ7ZK'),false)->'record',
  (select r->'record' from first),'repeating the same enrollment returns the same record');
select is(pg_temp.err(format('select atum.device_service_enroll(%L,%L,true)',current_setting('t.other'),pg_temp.body(1,current_setting('k.mini_ap'),'OTHERDEVICE'))),
  'PT409:matrix_conflict:enrollment_conflict','another person cannot take this device service ID');
select is(atum.device_service_registration(current_setting('t.other')::uuid,'b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b1c'),null,'another person never reads this registration');
select is(atum.device_service_registration(current_setting('t.owner')::uuid,'b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b1c')->>'approvalKey',current_setting('k.mb_ap'),
  'the owner reads the stored approval key a rotation is verified against');

-- ── Rotation chain ──────────────────────────────────────────────────────────────────
select is(pg_temp.err(format('select atum.device_service_enroll(%L,%L,true)',current_setting('t.owner'),pg_temp.body(2,current_setting('k.mb_ap2'),'MACBOOKQ7ZK'))),
  'P0001:matrix_denied:rotation_unauthorized','a rotation must name the previous approval key');
select is(pg_temp.err(format('select atum.device_service_enroll(%L,%L,false)',current_setting('t.owner'),
  pg_temp.body(2,current_setting('k.mb_ap2'),'MACBOOKQ7ZK',jsonb_build_object('previousApprovalKid','T9UfgAYiILq7nfB8dC1810vqnCVv2rzsr5U5G40TeiQ')))),
  'P0001:matrix_denied:rotation_unauthorized','a rotation the previous approval key did not sign is refused');
select is(pg_temp.err(format('select atum.device_service_enroll(%L,%L,true)',current_setting('t.owner'),
  pg_temp.body(2,current_setting('k.mb_ap2'),'MACBOOKQ7ZK',jsonb_build_object('previousApprovalKid',atum_private.key_id(pg_temp.unb64u(current_setting('k.mini_ap'))))))),
  'P0001:matrix_denied:rotation_unauthorized','a rotation naming another approval key is refused');
select is(pg_temp.err(format('select atum.device_service_enroll(%L,%L,true)',current_setting('t.owner'),
  pg_temp.body(3,current_setting('k.mb_ap2'),'MACBOOKQ7ZK',jsonb_build_object('previousApprovalKid','T9UfgAYiILq7nfB8dC1810vqnCVv2rzsr5U5G40TeiQ')))),
  'P0001:matrix_denied:rotation_unauthorized','a rotation cannot skip an epoch');
-- Same keys, epochs 2 and 3 (a Mac that signed in again keeps its keys), then the pack's rotation.
select is(atum.device_service_enroll(current_setting('t.owner')::uuid,
  pg_temp.body(2,current_setting('k.mb_ap'),'MACBOOK2',jsonb_build_object('previousApprovalKid','T9UfgAYiILq7nfB8dC1810vqnCVv2rzsr5U5G40TeiQ')),true)->>'outcome',
  'rotated','a rotation signed by the stored approval key moves to the next epoch');
select is(atum.device_service_enroll(current_setting('t.owner')::uuid,
  pg_temp.body(3,current_setting('k.mb_ap'),'MACBOOKQ7ZK',jsonb_build_object('previousApprovalKid','T9UfgAYiILq7nfB8dC1810vqnCVv2rzsr5U5G40TeiQ')),true)->'record'->>'enrollmentEpoch',
  '3','a rebind after sign-in is a rotation with the same keys');
create temporary table rotated on commit drop as select atum.device_service_enroll(current_setting('t.owner')::uuid,
  pg_temp.body(4,current_setting('k.mb_ap2'),'MACBOOKQ7ZK',jsonb_build_object('previousApprovalKid','T9UfgAYiILq7nfB8dC1810vqnCVv2rzsr5U5G40TeiQ','issuedAt',1791097200000)),true) r;
select is((select r->'record'->>'approvalKeyId' from rotated),atum_private.key_id(pg_temp.unb64u(current_setting('k.mb_ap2'))),'the rotated approval key replaces the old one');
select ok((select (r->'record'->>'rotatedAt') is not null and (r->'record'->>'enrollmentEpoch')='4' from rotated),'a rotation records when it happened');
select is((select string_agg(enrollment_epoch||':'||previous_approval_key_id,',' order by enrollment_epoch) from atum_private.device_service_rotations),
  '2:T9UfgAYiILq7nfB8dC1810vqnCVv2rzsr5U5G40TeiQ,3:T9UfgAYiILq7nfB8dC1810vqnCVv2rzsr5U5G40TeiQ,4:T9UfgAYiILq7nfB8dC1810vqnCVv2rzsr5U5G40TeiQ',
  'the chain names the approval key that authorized each rotation');
select is(pg_temp.err(format('select atum.device_service_enroll(%L,%L,true)',current_setting('t.owner'),
  pg_temp.body(5,current_setting('k.mb_ap'),'MACBOOKQ7ZK',jsonb_build_object('previousApprovalKid','T9UfgAYiILq7nfB8dC1810vqnCVv2rzsr5U5G40TeiQ')))),
  'P0001:matrix_denied:rotation_unauthorized','the retired approval key can no longer authorize a rotation');

-- ── One active service per Matrix device and per key ─────────────────────────────────
create function pg_temp.mini(p_device text,p_identity text) returns jsonb language sql as $$
  select pg_temp.body(1,current_setting('k.mini_ap'),p_device,jsonb_build_object('deviceServiceId','c6b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d',
    'displayName','Mac mini','identityKey',p_identity)) $$;
select is(pg_temp.err(format('select atum.device_service_enroll(%L,%L,false)',current_setting('t.owner'),pg_temp.mini('MACBOOKQ7ZK',current_setting('k.mini_id')))),
  'PT409:matrix_conflict:enrollment_conflict','a second service on the same Matrix device is a conflict');
select is(pg_temp.err(format('select atum.device_service_enroll(%L,%L,false)',current_setting('t.owner'),pg_temp.mini('MINIR8XLWP',current_setting('k.mb_id')))),
  'PT409:matrix_conflict:key_conflict','a key active in another service is a conflict');
select is(pg_temp.err(format('select atum.device_service_enroll(%L,%L,false)',current_setting('t.other'),pg_temp.mini('MINIR8XLWP',current_setting('k.mb_id')))),
  'PT409:matrix_conflict:key_conflict','a key active for another person is a conflict too');
select is(atum.device_service_enroll(current_setting('t.owner')::uuid,pg_temp.mini('MINIR8XLWP',current_setting('k.mini_id')),false)->>'outcome','enrolled',
  'the Mac mini enrolls with its own keys and device');

-- ── Lists ───────────────────────────────────────────────────────────────────────────
select is((select jsonb_agg(v->>'displayName' order by v->>'displayName') from jsonb_array_elements(atum.device_services_list(current_setting('t.owner')::uuid)->'deviceServices') v),
  '["Mac mini","MacBook Pro"]'::jsonb,'the owner lists their device services');
select is(atum.device_services_list(current_setting('t.other')::uuid),'{"deviceServices":[]}'::jsonb,'another person lists none of them');
-- A trusted cloud executor of the owner reads the registry through its controller.
select set_config('t.agent',atum.matrix_assign_agent(current_setting('t.owner')::uuid,'https://devices.test/','devices-agent','@devices-agent:devices.test')::text,true);
insert into atum.matrix_executors(id,owner,agent,kind,device,operation_id,state,expires_at)
  values('18000000-0000-4000-8000-0000000000e1',current_setting('t.owner')::uuid,current_setting('t.agent')::uuid,'cloud','ATUM_AGENT_DEVICES',gen_random_uuid(),'active',clock_timestamp()+interval '1 hour');
insert into atum_private.cloud_enrollments(owner,agent,kind,executor,controller,request_id,request_hash,disclosure_version,state,trust)
  values(current_setting('t.owner')::uuid,current_setting('t.agent')::uuid,'cloud','18000000-0000-4000-8000-0000000000e1','18000000-0000-4000-8000-0000000000c1',
    gen_random_uuid(),repeat('e',64),1,'active','trusted');
-- Reuse the registry enrollment bytes above, with a canonical personal agent.
\ir fixtures/0512_native_mac_ssh.seed.sql
create function pg_temp.native_list(p_digest text default repeat('d',64)) returns jsonb language sql as $$
 select atum.cloud_controller_devices_list_native('18000000-0000-4000-8000-0000000000c1',p_digest,'18000000-0000-4000-8000-0000000000e1',
 '{"executorId":"18000000-0000-4000-8000-0000000000e1","operation":"list_native"}')
$$;
create function pg_temp.enroll_input(p_extra jsonb default '{}') returns jsonb language sql as $$
 select jsonb_build_object('operation','ssh_enroll','deviceServiceId','b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b1c','enrollmentEpoch',4,
 'host',repeat('a',32)||'.mac.atumplatform.com','user','owner','hostKey',current_setting('t.key'))||p_extra
$$;
create function pg_temp.publish(p_agent uuid default current_setting('t.agent')::uuid,p_key text default current_setting('t.key')) returns jsonb language sql as $$
 select atum.cloud_controller_ssh_publish_key('18000000-0000-4000-8000-0000000000c1',repeat('d',64),'18000000-0000-4000-8000-0000000000e1',
 jsonb_build_object('executorId','18000000-0000-4000-8000-0000000000e1','operation','ssh_publish_key','agentId',p_agent,'publicKey',p_key))
$$;
create function pg_temp.keys() returns jsonb language sql as $$
 select atum.device_ssh_authorized_keys(current_setting('t.owner')::uuid,'{"operation":"ssh_authorized_keys"}')
$$;
select is(pg_temp.keys(),'[]'::jsonb,'empty successful query');
select ok(not exists(select 1 from jsonb_array_elements(pg_temp.native_list()->'deviceServices') d where d ? 'nativeSsh'),'unenrolled routes absent');
-- 0513 now requires a server-prepared host. The 1.3 pack itself stays immutable.
insert into atum_private.mac_routes(device,owner,label,tunnel_id,dns_id,state)
values('b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b1c',current_setting('t.owner')::uuid,repeat('a',32),gen_random_uuid()::text,repeat('b',32),'prepared');
create temporary table ssh_first as select atum.device_ssh_enroll(current_setting('t.owner')::uuid,pg_temp.enroll_input()) r;
select is((select r#>>'{nativeSsh,epoch}' from ssh_first),'4','SSH epoch binds current enrollment');
select is(atum.device_ssh_enroll(current_setting('t.owner')::uuid,pg_temp.enroll_input()),(select r from ssh_first),'identical bytes idempotent');
select is((select count(*)::int from jsonb_array_elements(pg_temp.native_list()->'deviceServices') d where d ? 'nativeSsh'),1,'only enrolled Mac exposes route');
select ok(not exists(select 1 from jsonb_array_elements(atum.cloud_controller_devices('18000000-0000-4000-8000-0000000000c1',repeat('d',64),
 '18000000-0000-4000-8000-0000000000e1','{"executorId":"18000000-0000-4000-8000-0000000000e1","operation":"list"}')->'deviceServices') d where d ? 'nativeSsh'),'legacy list has no new bytes');
select throws_ok($$select pg_temp.native_list(repeat('e',64))$$,'P0001','matrix_denied','stale controller refused');
select throws_ok($$select atum.device_ssh_enroll(current_setting('t.other')::uuid,pg_temp.enroll_input())$$,'P0001','matrix_not_found','cross-owner enroll refused');
select throws_ok($$select atum.device_ssh_enroll(current_setting('t.owner')::uuid,pg_temp.enroll_input('{"enrollmentEpoch":3}'))$$,'PT409','matrix_conflict','stale epoch conflicts');
select throws_ok($$select atum.device_ssh_enroll(current_setting('t.owner')::uuid,pg_temp.enroll_input('{"host":"Mac.example.com"}'))$$,'P0001','matrix_invalid','uppercase host refused');
select throws_ok($$select atum.device_ssh_enroll(current_setting('t.owner')::uuid,pg_temp.enroll_input('{"user":"root;id"}'))$$,'P0001','matrix_invalid','shell metacharacters refused');
select throws_ok($$select atum.device_ssh_enroll(current_setting('t.owner')::uuid,pg_temp.enroll_input('{"hostKey":"ssh-ed25519 AAAA"}'))$$,'P0001','matrix_invalid','short blob refused');
select ok(not atum_private.ssh_ed25519_valid('ssh-ed25519 '||encode(decode(repeat('00',51),'hex'),'base64')),'wrong embedded SSH type refused');
select throws_ok($$update atum_private.device_services set ssh_user=null where ssh_state='active'$$,'23514',null,'partial SSH fields refused');
select throws_ok($$select atum.device_ssh_enroll(current_setting('t.owner')::uuid,pg_temp.enroll_input('{"host":"changed.mac.atumplatform.com"}'))$$,'P0001','matrix_denied','0513 host is server-owned');
update atum_private.device_services set enrollment_epoch=5 where ssh_state='active';
select ok(not exists(select 1 from jsonb_array_elements(pg_temp.native_list()->'deviceServices') d where d ? 'nativeSsh'),'epoch change hides route');
select atum.device_ssh_enroll(current_setting('t.owner')::uuid,pg_temp.enroll_input('{"enrollmentEpoch":5}'));
select throws_ok($$select atum.device_ssh_revoke(current_setting('t.other')::uuid,'{"operation":"ssh_revoke","deviceServiceId":"b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b1c"}')$$,'P0001','matrix_not_found','cross-owner revoke refused');
select atum.device_ssh_revoke(current_setting('t.owner')::uuid,'{"operation":"ssh_revoke","deviceServiceId":"b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b1c"}');
select ok(not exists(select 1 from jsonb_array_elements(pg_temp.native_list()->'deviceServices') d where d ? 'nativeSsh'),'SSH revocation hides route');
select lives_ok($$select atum.device_ssh_revoke(current_setting('t.owner')::uuid,'{"operation":"ssh_revoke","deviceServiceId":"b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b1c"}')$$,'revoke repeat idempotent');
update atum_private.mac_routes set state='prepared'; -- fake completed re-prepare after revoke
select atum.device_ssh_enroll(current_setting('t.owner')::uuid,pg_temp.enroll_input('{"enrollmentEpoch":5}'));
select atum.device_service_revoke(current_setting('t.owner')::uuid,'b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b1c');
select ok(not exists(select 1 from jsonb_array_elements(pg_temp.native_list()->'deviceServices') d where d ? 'nativeSsh'),'device revocation hides route');
select throws_ok($$select atum.device_ssh_enroll(current_setting('t.owner')::uuid,pg_temp.enroll_input('{"enrollmentEpoch":5}'))$$,'P0001','matrix_denied','revoked device enroll refused');
savepoint files_only;
update atum_private.device_services set state='active',revoked_at=null,scopes=array['files'] where device_service_id='b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b1c';
select is(pg_temp.err(format('select atum.device_ssh_enroll(%L,%L)',current_setting('t.owner'),pg_temp.enroll_input('{"enrollmentEpoch":5}'))),
 'P0001:matrix_denied:not_eligible','files-only device cannot enroll SSH');
select ok(not exists(select 1 from jsonb_array_elements(pg_temp.native_list()->'deviceServices') d where d ? 'nativeSsh'),'files-only device has no route');
rollback to files_only;
select throws_ok($$select atum.device_ssh_enroll(current_setting('t.owner')::uuid,pg_temp.enroll_input('{"host":"database.internal"}'))$$,'P0001','matrix_invalid','internal hostname refused');
select throws_ok($$select atum.device_ssh_enroll(current_setting('t.owner')::uuid,pg_temp.enroll_input('{"host":"nested.host.mac.atumplatform.com"}'))$$,'P0001','matrix_invalid','nested DNS label refused');
select throws_ok($$update atum_private.device_services set ssh_host='database.internal' where ssh_host is not null$$,'23514',null,'table constraint refuses internal hostname');
create temporary table published as select pg_temp.publish() r;
select is(pg_temp.publish(),(select r from published),'public key repeat preserves updatedAt');
select is(pg_temp.keys(),jsonb_build_array((select r from published)),'authorized keys public response');
select throws_ok($$select pg_temp.publish(gen_random_uuid())$$,'P0001','matrix_denied','unknown agent refused');
select set_config('t.foreign',atum.matrix_assign_agent(current_setting('t.other')::uuid,'https://devices.test/','foreign-agent','@foreign-agent:devices.test')::text,true);
select throws_ok($$select pg_temp.publish(current_setting('t.foreign')::uuid)$$,'P0001','matrix_denied','cross-owner agent refused');
select throws_ok($$select pg_temp.publish(current_setting('t.agent')::uuid,'private material')$$,'P0001','matrix_invalid','private material refused');
select set_config('t.sibling',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('t.sibling')::uuid,'agent');
insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user)
 values(current_setting('t.owner')::uuid,current_setting('t.sibling')::uuid,'https://devices.test/','sibling-agent','@sibling-agent:devices.test');
insert into atum.assistants(owner_principal,principal,identity_id,display_name,is_default)
 values(current_setting('t.owner')::uuid,current_setting('t.sibling')::uuid,gen_random_uuid(),'Sibling fixture',false);
select is(pg_temp.err(format('select pg_temp.publish(%L)',current_setting('t.sibling'))),'P0001:matrix_denied:not_eligible','sibling agent publish refused');
savepoint sibling_binding;
update atum.matrix_executors set agent=current_setting('t.sibling')::uuid where id='18000000-0000-4000-8000-0000000000e1';
update atum_private.cloud_enrollments set agent=current_setting('t.sibling')::uuid where executor='18000000-0000-4000-8000-0000000000e1';
select is(pg_temp.err(format('select pg_temp.publish(%L)',current_setting('t.sibling'))),'PT409:matrix_conflict:key_conflict','duplicate owner key refused through bound sibling');
rollback to sibling_binding;
select throws_ok($$insert into atum_private.device_ssh_agent_keys(owner,agent,public_key) values(current_setting('t.owner')::uuid,current_setting('t.sibling')::uuid,current_setting('t.key'))$$,
 '23505',null,'table uniqueness fences concurrent duplicate keys');
savepoint inactive;
update atum.principals set state='suspended' where id=current_setting('t.agent')::uuid;
select is(pg_temp.keys(),'[]'::jsonb,'inactive agents dropped');
select throws_ok($$select pg_temp.publish()$$,'P0001','matrix_denied','inactive agent publish refused');
rollback to inactive;
savepoint retired;
update atum.assistants set is_default=false,display_name='Retired fixture',status='retired' where principal=current_setting('t.agent')::uuid;
select is(pg_temp.keys(),'[]'::jsonb,'retired agents dropped');
select is((select count(*)::int from atum_private.device_ssh_agent_keys where agent=current_setting('t.agent')::uuid),0,'retirement deletes stored key');
select throws_ok($$select pg_temp.publish(current_setting('t.sibling')::uuid)$$,'P0001','matrix_denied','retired agent cannot plant sibling key');
select throws_ok($$select pg_temp.publish()$$,'P0001','matrix_denied','retired agent publish refused');
rollback to retired;
select isnt(pg_temp.publish(current_setting('t.agent')::uuid,'ssh-ed25519 '||encode('\x0000000b7373682d6564323535313900000020'::bytea||decode(repeat('08',32),'hex'),'base64'))->>'publicKey',current_setting('t.key'),'key replacement');
update atum_private.cloud_enrollments set trust='recovery_needed' where executor='18000000-0000-4000-8000-0000000000e1';
select throws_ok($$select pg_temp.native_list()$$,'P0001','matrix_denied','untrusted controller refused');
select throws_ok($$select pg_temp.publish()$$,'P0001','matrix_denied','untrusted key publication refused');
select ok(not has_table_privilege('authenticated','atum_private.device_ssh_agent_keys','SELECT')
 and not has_table_privilege('service_role','atum_private.device_ssh_agent_keys','INSERT'),'no direct key grants');
select ok(not exists(select 1 from pg_proc p join pg_namespace n on n.oid=p.pronamespace
 where n.nspname='atum' and p.proname in ('device_ssh_enroll','device_ssh_revoke','device_ssh_authorized_keys','cloud_controller_devices_list_native','cloud_controller_ssh_publish_key')
 and (has_function_privilege('anon',p.oid,'EXECUTE') or has_function_privilege('authenticated',p.oid,'EXECUTE') or not has_function_privilege('service_role',p.oid,'EXECUTE'))),'five service-role-only RPCs');
select throws_ok($$select atum.device_ssh_enroll(current_setting('t.owner')::uuid,pg_temp.enroll_input(jsonb_build_object('host',E'founder.mac.atumplatform.com\n')))$$,'P0001','matrix_invalid','host final newline refused');
select throws_ok($$select atum.device_ssh_enroll(current_setting('t.owner')::uuid,pg_temp.enroll_input(jsonb_build_object('user',E'owner\n')))$$,'P0001','matrix_invalid','login final newline refused');
select ok(not atum_private.ssh_ed25519_valid(current_setting('t.key')||E'\n'),'key final newline refused');
select throws_ok($$select atum.cloud_controller_devices_list_native('18000000-0000-4000-8000-0000000000c1',repeat('d',64),'18000000-0000-4000-8000-0000000000e1',
 '{"executorId":"18000000-0000-4000-8000-0000000000e1","operation":"list_native","owner":"x"}')$$,'P0001','matrix_invalid','native list refuses injected owner');
select throws_ok($$select atum.device_ssh_authorized_keys(current_setting('t.owner')::uuid,'{"operation":"ssh_authorized_keys","owner":"x"}')$$,'P0001','matrix_invalid','key list refuses injected owner');
select throws_ok($$select atum.device_ssh_revoke(current_setting('t.owner')::uuid,'{"operation":"ssh_revoke","deviceServiceId":"x"}')$$,'P0001','matrix_invalid','revoke validates device id');
select throws_ok($$select atum.device_ssh_enroll(current_setting('t.owner')::uuid,null)$$,'P0001','matrix_invalid','null enrollment refused');
select ok(not has_column_privilege('authenticated','atum_private.device_services','ssh_host','UPDATE')
 and not has_column_privilege('anon','atum_private.device_services','ssh_host_key','SELECT'),'SSH columns have no client grants');
-- No savepoint here: rolling back to one would also roll back pgTAP's counter, so the printed
-- TAP would carry one more "ok" than finish() counts (CI compares the two).
update atum.principals set state='suspended' where id=current_setting('t.owner')::uuid;
select throws_ok($$select pg_temp.keys()$$,'P0001','matrix_denied','inactive owner cannot read keys');
update atum.principals set state='active' where id=current_setting('t.owner')::uuid;
select * from finish();
rollback;
