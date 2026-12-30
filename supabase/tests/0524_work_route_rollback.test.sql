\set ON_ERROR_STOP on
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
-- 0524 rollback keeps the change log (fix round 2, finding 10). The platform half of the Work route (contract spec/work-route/v1). Enrollment facts, the Mac-minted
-- grant carry, the revocation/agent-change sync (pull, page, ack), Mac events and the agent enrollment read.

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text; v_detail text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text,v_detail=pg_exception_detail;
  return v_state||':'||v_msg||coalesce(':'||nullif(v_detail,''),'');
end $$;

update atum_private.work_route_settings set access_team_domain=null,access_client_ids='{}',session_duration_seconds=3600; -- a fresh start, whatever an earlier run configured
-- ── Fixtures: an owner with two assistants, a second owner, one Mac with a prepared route ───────────────────────────
select set_config('w.owner',atum.matrix_resolve_principal('https://work.test','O-WORK-1')->>'principal',true);
select set_config('w.other',atum.matrix_resolve_principal('https://work.test','O-WORK-2')->>'principal',true);
select set_config('w.a1',atum.matrix_assign_agent(current_setting('w.owner')::uuid,'https://work.test','work-a1','@work-a1:work.test')::text,true);
select set_config('w.a2',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values (current_setting('w.a2')::uuid,'agent');
insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user)
  values (current_setting('w.owner')::uuid,current_setting('w.a2')::uuid,'https://work.test','work-a2','@work-a2:work.test');
insert into atum.assistants(owner_principal,principal,identity_id,display_name,is_default)
  values (current_setting('w.owner')::uuid,current_setting('w.a2')::uuid,gen_random_uuid(),'Work fixture two',false);
select set_config('w.dev','b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b1c',true);
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,
  matrix_user_id,matrix_device_id,matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state)
select current_setting('w.dev')::uuid,current_setting('w.owner')::uuid,'MacBook Pro','26.6.2',k,atum_private.key_id(k),k,atum_private.key_id(k),'@w:work.test','WORKMAC',
  'aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,array['terminal'],array['fixture'],'active'
from (select atum_private.p256_spki('MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEn7MS_Ta1NcBesRiLAERvMa8mF_C4HIXDTWMQNKoAG53QotMH0l6fM9PMoM3sLL9Fss8ZWenswDiW5Fod98NpNg') k) f;

create function pg_temp.enroll(p_extra jsonb default '{}',p_epoch int default 1,p_owner uuid default current_setting('w.owner')::uuid) returns jsonb language sql as $$
  select atum.device_service_work_enroll(p_owner,jsonb_build_object('operation','work_enroll','deviceServiceId',current_setting('w.dev'),
    'socketPath','/Users/nm/.atum/w/0123456789ab/g','gateId',jsonb_build_object('deviceServiceId',current_setting('w.dev'),'accountId',p_owner,'routeEpoch',p_epoch))||p_extra) $$;
create function pg_temp.pull(p_applied bigint,p_epoch int default 1,p_owner uuid default current_setting('w.owner')::uuid) returns jsonb language sql as $$
  select atum.device_service_work_sync_pull(p_owner,jsonb_build_object('operation','work_sync_pull','deviceServiceId',current_setting('w.dev'),'accountId',p_owner,'appliedSeq',p_applied,'routeEpoch',p_epoch)) $$;
create function pg_temp.ack(p_applied bigint,p_settled bigint,p_epoch int default 1) returns jsonb language sql as $$
  select atum.device_service_work_sync_ack(current_setting('w.owner')::uuid,jsonb_build_object('operation','work_sync_ack','deviceServiceId',current_setting('w.dev'),
    'accountId',current_setting('w.owner'),'appliedSeq',p_applied,'settledSeq',p_settled,'routeEpoch',p_epoch,'appliedAt',1790000000000)) $$;
-- Mac events are ordered by the Mac's own time: each helper call is later than the one before, unless a test names the time.
create sequence pg_temp.evat start 1795000000000 increment 1000;
create function pg_temp.event(p_kind text,p_epoch int,p_agent uuid default null,p_gen int default null,p_at bigint default null) returns jsonb language sql as $$
  select atum.device_service_work_mac_event(current_setting('w.owner')::uuid,jsonb_build_object('operation','work_mac_event','deviceServiceId',current_setting('w.dev'),
    'accountId',current_setting('w.owner'),'kind',p_kind,'routeEpoch',p_epoch,'at',coalesce(p_at,nextval('pg_temp.evat')))
    ||case when p_agent is null then '{}'::jsonb else jsonb_build_object('agentPrincipal',p_agent,'agentGeneration',p_gen) end) $$;
create function pg_temp.sealed(p_n int default 1) returns text language sql as $$
  select 'v1.AAAAAAAAAAAAAAAA.BBBBBBBBBBBBBBBBBBBBBB.'||repeat('C',40+p_n) $$;
create function pg_temp.carry(p_agent uuid,p_gen int,p_minted bigint,p_expires bigint,p_epoch int default 1,p_sealed text default null) returns jsonb language sql as $$
  select atum.device_service_work_grant_carry(current_setting('w.owner')::uuid,jsonb_build_object('operation','work_grant_carry','deviceServiceId',current_setting('w.dev'),
    'gateId',jsonb_build_object('deviceServiceId',current_setting('w.dev'),'accountId',current_setting('w.owner'),'routeEpoch',p_epoch),
    'agentPrincipal',p_agent,'agentGeneration',p_gen,'mintedAt',p_minted,'expiresAt',p_expires),coalesce(p_sealed,pg_temp.sealed()),1) $$;
create function pg_temp.now_ms() returns bigint language sql as $$ select floor(extract(epoch from clock_timestamp())*1000)::bigint $$;


insert into atum_private.mac_routes(device,owner,label,tunnel_id,dns_id,state)
  values (current_setting('w.dev')::uuid,current_setting('w.owner')::uuid,'0123456789abcdef0123456789abcdef','00000000-0000-4000-8000-000000000001',repeat('a',32),'prepared');
select atum.work_route_provision(current_setting('w.dev')::uuid,repeat('a',64));
select atum.work_route_configure('atumplatform.cloudflareaccess.com',array['abcdefghijklmnop.access'],3600);

-- ── A Mac that had NOT pulled the last change when 0524 was rolled back reads it after the re-apply ─────────────────────
select ok(pg_temp.enroll('{"workGrant":{"acceptedAt":1790000000000,"routeEpoch":1}}')->'work' is not null,'setup: the Mac enrolls and has accepted the Work screen');
create temporary table rb1 on commit drop as select pg_temp.pull(0) p;
select is((select count(*)::int from rb1,jsonb_array_elements(p->'changes')),2,'setup: it is told about both assistants (changes 1 and 2)');
select pg_temp.ack(2,2);
-- a platform-made change the Mac has not pulled: the assistant is suspended
update atum.principals set state='suspended' where id=current_setting('w.a1')::uuid;
select is((select head_seq::int from atum_private.work_routes),3,'setup: the platform is at 3, the Mac at 2');

\i :down0526
\i :down0524

select is((select head_seq||'/'||applied_seq from atum_private.work_routes),'3/2','the rollback kept the sequence numbers');
select is((select count(*)::int from atum_private.work_sync_changes_kept),3,'... and the change log, whole');
select is(to_regclass('atum_private.work_sync_changes'),null,'... under its kept name');

\i :up0524
\i :up0526

select is(to_regclass('atum_private.work_sync_changes_kept'),null,'the re-apply took the kept log back');
select is((select route_state from atum_private.work_routes),'closed','the route is held closed until the Mac reports it open again');
create temporary table rb2 on commit drop as select pg_temp.pull(2) p;
select is((select string_agg((c->>'seq')||':'||(c->>'kind'),',' order by (c->>'seq')::int) from rb2,jsonb_array_elements(p->'changes') c where (c->>'seq')::int<=3),'3:agent_removed','the Mac reads the change it had not pulled, at its own sequence number, with no gap');
select is((select min((c->>'seq')::int) from rb2,jsonb_array_elements(p->'changes') c),3,'... and the first change after its applied sequence is the next one');
select is((select max((c->>'seq')::int)-min((c->>'seq')::int)+1-count(*) from rb2,jsonb_array_elements(p->'changes') c)::int,0,'the page is contiguous');

-- 0523's rollback takes the kept log with the sequence numbers (it refuses while a Mac relies on them, and lets go only on the operator's word)
\i :down0526
\i :down0524
select is((select count(*)::int from pg_class where relname='work_sync_changes_kept'),1,'setup: the log is kept again');
select set_config('atum.work_route_discard_sync_sequences','on',true);
\i :down0523
select is(to_regclass('atum_private.work_sync_changes_kept'),null,'0523''s rollback takes the kept log with the sequence numbers');
select is(to_regclass('atum_private.work_routes'),null,'... and the routes');

select * from finish();
rollback;
