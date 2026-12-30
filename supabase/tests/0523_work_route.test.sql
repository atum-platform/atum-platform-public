\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
-- 0523/0524: the platform half of the Work route (contract spec/work-route/v1). Enrollment facts, the Mac-minted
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

-- ── Privileges ──────────────────────────────────────────────────────────────────────────────────────────────────────
select ok(not has_table_privilege('service_role','atum_private.work_routes','SELECT') and not has_table_privilege('service_role','atum_private.work_grants','SELECT')
  and not has_table_privilege('service_role','atum_private.work_sync_changes','SELECT') and not has_table_privilege('service_role','atum_private.work_route_settings','SELECT')
  and not has_table_privilege('authenticated','atum_private.work_grants','SELECT'),'the Work tables are private; only the RPCs reach them');
select ok(has_function_privilege('service_role','atum.device_service_work_sync_pull(uuid,jsonb)','EXECUTE')
  and has_function_privilege('service_role','atum.agent_runtime_work_enrollments(text)','EXECUTE')
  and not has_function_privilege('anon','atum.device_service_work_grant_carry(uuid,jsonb,text,integer)','EXECUTE')
  and not has_function_privilege('authenticated','atum.work_route_provision(uuid,text)','EXECUTE')
  and not has_function_privilege('service_role','atum_private.work_sync_refresh(uuid)','EXECUTE')
  and not has_function_privilege('service_role','atum_private.work_cutoff_agent(uuid,uuid,text)','EXECUTE')
  and not has_function_privilege('service_role','atum_private.work_route_cutoff(uuid)','EXECUTE')
  and not has_function_privilege('authenticated','atum_private.work_agent_withdraw(uuid,uuid)','EXECUTE'),'only the service composition calls the RPCs; the internals are not callable');
select ok(not exists(select 1 from information_schema.columns where table_schema='atum_private' and table_name in ('work_routes','work_route_settings','work_sync_changes','work_agent_state','work_mac_events')
  and (column_name ilike '%secret%' or column_name ilike '%token%' or column_name ilike '%grant' and table_name<>'work_routes')),'no secret or token column exists outside the sealed grant');

-- ── Enrollment facts ────────────────────────────────────────────────────────────────────────────────────────────────
select is(atum.device_service_work_facts_list(current_setting('w.owner')::uuid),'{"work":{}}'::jsonb,'T13: a Mac that never enrolled for Work has no work block');
select is(pg_temp.err(format('select atum.device_service_work_sync_pull(%L,%L)',current_setting('w.owner'),jsonb_build_object('operation','work_sync_pull','deviceServiceId',current_setting('w.dev'),
  'accountId',current_setting('w.owner'),'appliedSeq',0,'routeEpoch',1))),'P0001:matrix_not_found:not_enrolled','a Mac with no Work enrollment has nothing to sync');
select is(pg_temp.err(format('select atum.work_route_provision(%L,%L)',current_setting('w.dev'),repeat('a',64))),'P0001:matrix_denied:not_prepared','the tag is refused until the Mac route is prepared');
insert into atum_private.mac_routes(device,owner,label,tunnel_id,dns_id,state)
  values (current_setting('w.dev')::uuid,current_setting('w.owner')::uuid,'0123456789abcdef0123456789abcdef','00000000-0000-4000-8000-000000000001',repeat('a',32),'prepared');
select is(atum.work_route_provision(current_setting('w.dev')::uuid,repeat('a',64))->>'workHostname','work-0123456789abcdef0123456789abcdef.atumplatform.com',
  'the Work hostname is derived from the prepared Mac route, beside the Mac''s own');
select is(pg_temp.err(format('select atum.work_route_provision(%L,%L)',current_setting('w.dev'),repeat('b',64))),'PT409:matrix_conflict:audience_conflict','an audience tag is write-once per route');
select is(pg_temp.err(format('select atum.work_route_provision(%L,%L)',current_setting('w.dev'),'ZZ')),'P0001:matrix_invalid:invalid','a malformed tag is invalid');
select is(atum.work_route_provision(current_setting('w.dev')::uuid,repeat('a',64))->>'deviceServiceId',current_setting('w.dev'),'a replayed provisioner is idempotent');
select is(pg_temp.err(format('select atum.work_route_configure(%L,%L,3600)','x.cloudflareaccess.com',array['abcdefghijklmnop.access'])),'P0001:matrix_invalid:invalid','a short team domain is invalid');
select is(pg_temp.err(format('select atum.work_route_configure(%L,%L,3600)','atumplatform.cloudflareaccess.com',array['abcdefghijklmnop.access','bbcdefghijklmnop.access','cbcdefghijklmnop.access'])),
  'P0001:matrix_invalid:invalid','a third Client ID is refused (D20: one, or two during a rotation)');
select is(pg_temp.err(format('select atum.work_route_configure(%L,%L,3600)','atumplatform.cloudflareaccess.com',array['abcdefghijklmnop.access','abcdefghijklmnop.access'])),
  'P0001:matrix_invalid:invalid','the two Client IDs must differ');
select is(pg_temp.err(format('select atum.work_route_configure(%L,%L,10)','atumplatform.cloudflareaccess.com',array['abcdefghijklmnop.access'])),'P0001:matrix_invalid:invalid','a session below 60 s is invalid');
select is(pg_temp.err(format('select pg_temp.enroll(%L)','{"hostname":"evil.example.com"}')),'P0001:matrix_invalid:invalid','a client cannot name a hostname: an unknown field is refused');
select is(pg_temp.err(format('select pg_temp.enroll(%L)','{"accessAudienceTag":"x"}')),'P0001:matrix_invalid:invalid','a client cannot name an audience tag');
select is(pg_temp.err(format('select pg_temp.enroll(%L)','{"socketPath":"/Users/nm/.atum/w/abcdef012345/g"}'::text||'')),'no error','a valid socket path enrolls (replaces the earlier report)');
-- 0528 narrows the accepted path to the gate's exact shape at the table (a trigger), so work_enroll refuses anything else with the same error
select is(pg_temp.err(format('select pg_temp.enroll(%L)','{"socketPath":"/var/run/docker.sock"}')),'P0001:matrix_invalid:invalid','a socket outside the gate shape is invalid (0528)');
select is(pg_temp.err(format('select pg_temp.enroll(%L)',jsonb_build_object('socketPath','/'||repeat('a',100)))),'P0001:matrix_invalid:invalid','a socket path over 100 bytes is invalid');
select is(pg_temp.err(format('select pg_temp.enroll(%L)',jsonb_build_object('gateId',jsonb_build_object('deviceServiceId',current_setting('w.dev'),'accountId',current_setting('w.other'),'routeEpoch',1)))),
  'P0001:matrix_invalid:invalid','a gate id naming another account is invalid');
select is(pg_temp.err(format('select pg_temp.enroll(%L)',jsonb_build_object('workGrant',jsonb_build_object('acceptedAt',pg_temp.now_ms()+3600000,'routeEpoch',1)))),
  'P0001:matrix_invalid:invalid','a consent from the future is invalid');
select is(pg_temp.err(format('select pg_temp.enroll(%L)',jsonb_build_object('workGrant',jsonb_build_object('acceptedAt',1790000000000,'routeEpoch',2)))),
  'P0001:matrix_invalid:invalid','a consent at an epoch the route has not reached is invalid');
select is(pg_temp.err(format('select pg_temp.enroll(%L,1,%L)','{}',current_setting('w.other'))),'P0001:matrix_not_found','another owner cannot enroll this Mac');
select is(pg_temp.enroll()->'work','null'::jsonb,'with no Access settings configured the facts stay incomplete: no work block');
select ok(atum.work_route_configure('atumplatform.cloudflareaccess.com',array['abcdefghijklmnop.access'],3600) is not null,'the operator configures the shared edge token''s Client ID');
select is(pg_temp.enroll()->'work',jsonb_build_object('surface','work','workHostname','work-0123456789abcdef0123456789abcdef.atumplatform.com',
  'workUrl','https://work-0123456789abcdef0123456789abcdef.atumplatform.com/agent/mcp','accessTeamDomain','atumplatform.cloudflareaccess.com','accessAudienceTag',repeat('a',64),
  'accessClientIds',jsonb_build_array('abcdefghijklmnop.access'),'sessionDurationSeconds',3600,'socketPath','/Users/nm/.atum/w/0123456789ab/g',
  'gateId',jsonb_build_object('deviceServiceId',current_setting('w.dev'),'accountId',current_setting('w.owner'),'routeEpoch',1)),
  'the facts are exactly work.enrollment.facts, no workGrant before consent');
select is(pg_temp.enroll(jsonb_build_object('workGrant',jsonb_build_object('acceptedAt',1790000000000,'routeEpoch',1)))->'work'->'workGrant',
  '{"acceptedAt":1790000000000,"routeEpoch":1}'::jsonb,'the Mac''s consent (D9) is recorded');
select is(pg_temp.enroll()->'work'->'workGrant'->>'acceptedAt','1790000000000','a later enrollment without a consent keeps the earlier one');
select is(atum.device_service_work_facts_list(current_setting('w.owner')::uuid)->'work'->current_setting('w.dev')->>'workHostname','work-0123456789abcdef0123456789abcdef.atumplatform.com','the owner read keys the facts by device');
select is(atum.device_service_work_facts_list(current_setting('w.other')::uuid),'{"work":{}}'::jsonb,'another owner reads none');
update atum_private.mac_route_settings set host_suffix='.example.net';
select is(atum_private.work_facts(current_setting('w.dev')::uuid)->>'workHostname','work-0123456789abcdef0123456789abcdef.example.net','the hostname follows the SQL host settings, never a client');
update atum_private.mac_route_settings set host_suffix='.atumplatform.com';
update atum_private.mac_routes set state='teardown_pending';
select is(atum_private.work_facts(current_setting('w.dev')::uuid),null,'a withdrawn Mac route withdraws the Work facts');
update atum_private.mac_routes set state='prepared';

-- ── The sync: nothing before consent, then the entitled agents, then deltas ─────────────────────────────────────────
-- (reset the consent so the first pull is before acceptance)
update atum_private.work_routes set grant_accepted_ms=null,grant_epoch=null;
select is(pg_temp.pull(0)-'issuedAt',jsonb_build_object('deviceServiceId',current_setting('w.dev'),'accountId',current_setting('w.owner'),
  'fromSeq',0,'headSeq',0,'entitled','[]'::jsonb,'changes','[]'::jsonb,'hasMore',false),'before the Work screen is accepted the platform names no agent');
update atum_private.work_routes set grant_accepted_ms=1790000000000,grant_epoch=1;
create temporary table page1 on commit drop as select pg_temp.pull(0) p;
select is((select p->'entitled' from page1),(select jsonb_agg(x order by x) from (select current_setting('w.a1')::uuid x union all select current_setting('w.a2')::uuid) s),'after consent every active assistant is entitled');
select is((select jsonb_agg(c->>'kind') from page1,jsonb_array_elements(p->'changes') c),'["agent_added","agent_added"]'::jsonb,'the first pull carries one agent_added per assistant');
select is((select jsonb_agg((c->>'seq')::int) from page1,jsonb_array_elements(p->'changes') c),'[1,2]'::jsonb,'sequence numbers are gap-free from 1');
select is((select p->>'headSeq' from page1)||(select p->>'fromSeq' from page1),'20','head 2, from 0');
select is((select array_agg(k order by k) from page1,jsonb_object_keys(p) k),array['accountId','changes','deviceServiceId','entitled','fromSeq','hasMore','headSeq','issuedAt'],'the page carries exactly work.sync.page''s keys');
select is(pg_temp.pull(2)->'changes','[]'::jsonb,'a second pull at the head carries no change (no duplicate announcements)');
select is(pg_temp.pull(0)->'changes'->0->>'seq','1','a pull from 0 replays the log from the start (a Mac that lost its state)');
select is(pg_temp.err('select pg_temp.pull(0,0)'),'P0001:matrix_invalid:invalid','a route epoch of 0 is invalid');
select is(pg_temp.err(format('select pg_temp.pull(0,1,%L)',current_setting('w.other'))),'P0001:matrix_not_found','another owner cannot pull this Mac''s log');
select is(pg_temp.err(format('select atum.device_service_work_sync_pull(%L,%L)',current_setting('w.owner'),jsonb_build_object('operation','work_sync_pull','deviceServiceId',current_setting('w.dev'),
  'accountId',current_setting('w.other'),'appliedSeq',0,'routeEpoch',1))),'P0001:matrix_invalid:invalid','a pull naming another account is invalid');
select is(pg_temp.err(format('select atum.device_service_work_sync_pull(%L,%L)',current_setting('w.owner'),jsonb_build_object('operation','work_sync_pull','deviceServiceId',current_setting('w.dev'),
  'accountId',current_setting('w.owner'),'appliedSeq',0,'routeEpoch',1,'extra',true))),'P0001:matrix_invalid:invalid','an unknown pull field is refused');
select is(pg_temp.pull(7)->>'fromSeq',(pg_temp.pull(7)->>'headSeq'),'a Mac ahead of the head gets fromSeq clamped to the head');
select ok((pg_temp.pull(7)->>'headSeq')::int<7 and pg_temp.pull(7)->'changes'='[]'::jsonb,'... and a head behind its applied sequence: the contract''s regression, which the Mac reads as stale');
select is((select head_seq from atum_private.work_routes),2::bigint,'a regression never lowers the platform''s head');

-- ack
select is(pg_temp.err('select pg_temp.ack(5,1)'),'PT409:matrix_conflict:ahead_of_head','an ack ahead of the head is refused');
select is(pg_temp.err('select pg_temp.ack(1,2)'),'P0001:matrix_invalid:invalid','settled cannot pass applied');
select is(pg_temp.err('select pg_temp.ack(2,2,0)'),'P0001:matrix_invalid:invalid','an ack at route epoch 0 is invalid');
select is(pg_temp.ack(2,1),jsonb_build_object('deviceServiceId',current_setting('w.dev'),'appliedSeq',2,'settledSeq',1,'headSeq',2),'applied 2, settled 1');
select is(pg_temp.ack(1,0)->>'appliedSeq','2','an older ack never lowers the applied sequence');
select is(pg_temp.ack(2,2)->>'settledSeq','2','settled moves forward when the Mac reports every row stopped or settled');
select is(atum_private.work_sync_delay_ms(current_setting('w.dev')::uuid)->>'acked','2','U37: both changes were acknowledged');
select ok((atum_private.work_sync_delay_ms(current_setting('w.dev')::uuid)->>'maxMs')::bigint between 0 and 60000,'U37: platform made_at to ack in-test is far inside the 60 s sync interval');
select is(atum_private.work_sync_delay_ms(current_setting('w.dev')::uuid)->>'pending','0','nothing is left unacknowledged');

-- platform-made changes: an owner deletes an assistant; the owner removes one from this Mac
update atum.principals set state='suspended' where id=current_setting('w.a2')::uuid;
create temporary table page2 on commit drop as select pg_temp.pull(2) p;
select is((select c->>'kind'||':'||(c->>'scope')||':'||(c->>'agentPrincipal') from page2,jsonb_array_elements(p->'changes') c),'agent_removed:owner:'||current_setting('w.a2'),'an assistant the owner suspended or deleted is agent_removed, scope owner');
select is((select p->'entitled' from page2),jsonb_build_array(current_setting('w.a1')),'the entitled list shrinks');
select is((select (p->>'headSeq')::int from page2),3,'the change is seq 3 in the same pull that noticed it: the platform adds no delay of its own');
update atum.principals set state='active' where id=current_setting('w.a2')::uuid;
select is(atum.device_service_work_agent_set(current_setting('w.owner')::uuid,jsonb_build_object('operation','work_agent_remove','deviceServiceId',current_setting('w.dev'),'agentPrincipal',current_setting('w.a1')))->>'excluded','true',
  'the owner removes an assistant from this Mac only');
create temporary table page3 on commit drop as select pg_temp.pull(3) p;
select is((select string_agg(c->>'kind'||':'||coalesce(c->>'scope','-'),',' order by (c->>'seq')::int) from page3,jsonb_array_elements(p->'changes') c),'agent_added:-,agent_removed:this_mac','a returned assistant is added, a this-Mac removal is scope this_mac');
select is(pg_temp.pull(5)->'entitled',jsonb_build_array(current_setting('w.a2')),'only the other assistant stays entitled on this Mac');
select is(pg_temp.err(format('select atum.device_service_work_agent_set(%L,%L)',current_setting('w.owner'),jsonb_build_object('operation','work_agent_remove','deviceServiceId',current_setting('w.dev'),'agentPrincipal',gen_random_uuid()))),
  'P0001:matrix_denied:not_eligible','the owner cannot name an agent that is not theirs');
select atum.device_service_work_agent_set(current_setting('w.owner')::uuid,jsonb_build_object('operation','work_agent_add','deviceServiceId',current_setting('w.dev'),'agentPrincipal',current_setting('w.a1')));
select is(pg_temp.pull(5)->'changes'->0->>'kind','agent_added','adding it back is agent_added');
select is(pg_temp.ack(6,6)->>'headSeq','6','acked to the head');

-- paging
insert into atum_private.work_sync_changes(device_service_id,seq,kind,agent_principal)
  select current_setting('w.dev')::uuid,6+g,'agent_added',gen_random_uuid() from generate_series(1,300) g;
update atum_private.work_routes set head_seq=306;
select is(jsonb_array_length(pg_temp.pull(6)->'changes'),256,'a page carries at most 256 changes');
select is(pg_temp.pull(6)->>'hasMore','true','... and says there is more');
select is(pg_temp.pull(262)->>'hasMore','false','the last page says there is no more');
delete from atum_private.work_sync_changes where seq>6; update atum_private.work_routes set head_seq=6;

-- ── Mac events and epochs ───────────────────────────────────────────────────────────────────────────────────────────
select is(pg_temp.err('select pg_temp.event(''route_closed'',1,gen_random_uuid(),1)'),'P0001:matrix_invalid:invalid','a route event names no agent');
select is(pg_temp.err(format('select atum.device_service_work_mac_event(%L,%L)',current_setting('w.owner'),jsonb_build_object('operation','work_mac_event','deviceServiceId',current_setting('w.dev'),
  'accountId',current_setting('w.owner'),'kind','agent_closed','routeEpoch',1,'at',1))),'P0001:matrix_invalid:invalid','an agent event needs its agent and generation');
select is(pg_temp.err('select pg_temp.event(''agent_closed'',1,gen_random_uuid(),1)'),'P0001:matrix_denied:not_eligible','the Mac cannot name an agent the platform does not know on this Mac');
select is(pg_temp.err('select pg_temp.event(''route_sideways'',1)'),'P0001:matrix_invalid:invalid','an unknown event kind is invalid');
select is(pg_temp.event('route_opened',1)->>'routeState','open','route_opened');
select is(pg_temp.event('route_opened',3)->>'routeEpoch','3','the epoch moves forward with the Mac');
select is(pg_temp.err('select pg_temp.event(''route_closed'',2)'),'PT409:matrix_conflict:stale_epoch','an event behind the recorded epoch is refused');
select is(pg_temp.err('select pg_temp.pull(6,2)'),'PT409:matrix_conflict:stale_epoch','a pull behind the recorded epoch is refused');
select is(pg_temp.err('select pg_temp.ack(6,6,2)'),'PT409:matrix_conflict:stale_epoch','an ack behind the recorded epoch is refused');
select is(pg_temp.err('select pg_temp.enroll(''{}'',2)'),'PT409:matrix_conflict:stale_epoch','an enrollment behind the recorded epoch is refused');
select is(pg_temp.ack(6,6,3)->>'headSeq','6','an ack at the current epoch is accepted');

-- ── Grants ──────────────────────────────────────────────────────────────────────────────────────────────────────────
select is(pg_temp.event('route_closed',3)->>'routeState','closed','route_closed');
select is(pg_temp.err(format('select pg_temp.carry(%L,1,%s,%s,3)',current_setting('w.a1'),pg_temp.now_ms(),pg_temp.now_ms()+3600000)),'P0001:matrix_denied:route_closed','a grant is refused while the Mac''s route is closed');
select pg_temp.event('route_opened',3);
select is(pg_temp.err(format('select pg_temp.carry(%L,1,%s,%s,3,%L)',current_setting('w.a1'),pg_temp.now_ms(),pg_temp.now_ms()+3600000,'plaintext-grant')),'P0001:matrix_invalid:invalid','only a sealed envelope is stored');
select is(pg_temp.err(format('select pg_temp.carry(%L,1,%s,%s,3)',current_setting('w.a1'),pg_temp.now_ms(),pg_temp.now_ms()-1000)),'P0001:matrix_invalid:invalid','an expired grant is refused');
select is(pg_temp.err(format('select pg_temp.carry(%L,1,%s,%s,3)',current_setting('w.a1'),pg_temp.now_ms(),pg_temp.now_ms()+2592000000+5000)),'P0001:matrix_invalid:invalid','a grant longer than the contract''s 30 days is refused');
select is(pg_temp.err(format('select pg_temp.carry(%L,1,%s,%s,3)',current_setting('w.a1'),pg_temp.now_ms()+600000,pg_temp.now_ms()+3600000)),'P0001:matrix_invalid:invalid','a grant minted in the future is refused');
select is(pg_temp.err(format('select pg_temp.carry(%L,1,%s,%s,2)',current_setting('w.a1'),pg_temp.now_ms(),pg_temp.now_ms()+3600000)),'PT409:matrix_conflict:stale_epoch','a grant at an older route epoch is refused');
select is(pg_temp.err(format('select pg_temp.carry(%L,1,%s,%s,3)',gen_random_uuid(),pg_temp.now_ms(),pg_temp.now_ms()+3600000)),'P0001:matrix_denied:not_eligible','an agent that is not entitled gets no grant');
select is((pg_temp.carry(current_setting('w.a1')::uuid,2,pg_temp.now_ms()-5000,pg_temp.now_ms()+3600000,3))::jsonb ? 'grant' or false,false,'the carry reply never contains the grant');
select is((select sealed from atum_private.work_grants where agent_principal=current_setting('w.a1')::uuid),pg_temp.sealed(),'only the sealed envelope is stored');
select is(pg_temp.err(format('select pg_temp.carry(%L,1,%s,%s,3)',current_setting('w.a1'),pg_temp.now_ms(),pg_temp.now_ms()+3600000)),'PT409:matrix_conflict:stale_generation','a grant for an older agent generation is stale');
select is(pg_temp.err(format('select pg_temp.carry(%L,2,%s,%s,3)',current_setting('w.a1'),pg_temp.now_ms()-60000,pg_temp.now_ms()+3600000)),'PT409:matrix_conflict:stale_grant','an older re-mint never replaces a newer grant');
select is(pg_temp.carry(current_setting('w.a1')::uuid,2,pg_temp.now_ms(),pg_temp.now_ms()+7200000,3,pg_temp.sealed(2))->>'agentGeneration','2','a re-mint replaces the live grant');
select is((select count(*)::int from atum_private.work_grants where agent_principal=current_setting('w.a1')::uuid),1,'one live grant per (Mac, agent)');
select is((select sealed from atum_private.work_grants where agent_principal=current_setting('w.a1')::uuid),pg_temp.sealed(2),'... and it is the newer one');
select is(pg_temp.carry(current_setting('w.a2')::uuid,1,pg_temp.now_ms(),pg_temp.now_ms()+3600000,3)->>'agentPrincipal',current_setting('w.a2'),'the second assistant gets its own grant');
-- a Mac-side revocation
select is(pg_temp.err('select pg_temp.event(''agent_closed'',3,'''||current_setting('w.a1')||''',2)'),'no error','the Mac reports that it closed agent 1 at generation 2');
select is((select count(*)::int from atum_private.work_grants where agent_principal=current_setting('w.a1')::uuid),0,'the platform drops the grant the Mac revoked');
select is((select generation from atum_private.work_agent_state where agent_principal=current_setting('w.a1')::uuid),2,'the generation the Mac reported is kept, forward only');
select is(pg_temp.err(format('select pg_temp.carry(%L,2,%s,%s,3)',current_setting('w.a1'),pg_temp.now_ms(),pg_temp.now_ms()+3600000)),'PT409:matrix_conflict:stale_generation','a close keeps its generation: a carry at the closed generation is refused (a newer transition is required)');
select is((select closed_generation from atum_private.work_agent_state where agent_principal=current_setting('w.a1')::uuid),2,'the close is remembered on the agent, not in a grant row');
select is(pg_temp.err(format('select pg_temp.carry(%L,3,%s,%s,3)',current_setting('w.a1'),pg_temp.now_ms(),pg_temp.now_ms()+3600000)),'no error','a grant above the closed generation is accepted');
select pg_temp.event('agent_opened',3,current_setting('w.a1')::uuid,4);
select is((select count(*)::int from atum_private.work_grants where agent_principal=current_setting('w.a1')::uuid),0,'moving past a generation kills the older grants');
-- the owner removes the assistant from this Mac: no grant
select pg_temp.carry(current_setting('w.a1')::uuid,5,pg_temp.now_ms(),pg_temp.now_ms()+3600000,3);
select atum.device_service_work_agent_set(current_setting('w.owner')::uuid,jsonb_build_object('operation','work_agent_remove','deviceServiceId',current_setting('w.dev'),'agentPrincipal',current_setting('w.a1')));
select is((select count(*)::int from atum_private.work_grants where agent_principal=current_setting('w.a1')::uuid),0,'a this-Mac removal drops the agent''s grant');
select is(pg_temp.err(format('select pg_temp.carry(%L,6,%s,%s,3)',current_setting('w.a1'),pg_temp.now_ms(),pg_temp.now_ms()+3600000)),'P0001:matrix_denied:not_eligible','... and refuses a new one');
select atum.device_service_work_agent_set(current_setting('w.owner')::uuid,jsonb_build_object('operation','work_agent_add','deviceServiceId',current_setting('w.dev'),'agentPrincipal',current_setting('w.a1')));
select is(pg_temp.err(format('select pg_temp.carry(%L,6,%s,%s,3)',current_setting('w.a1'),pg_temp.now_ms(),pg_temp.now_ms()+3600000)),'P0001:matrix_denied:not_eligible','put back, a grant waits for the Mac to apply the removal it was sent');
select pg_temp.ack(8,8,3);
-- a newer route epoch kills every older-epoch grant
select pg_temp.carry(current_setting('w.a1')::uuid,6,pg_temp.now_ms(),pg_temp.now_ms()+3600000,3);
select pg_temp.event('route_closed',4);
select is((select count(*)::int from atum_private.work_grants),0,'a newer route epoch drops every grant minted at an older one');
select pg_temp.event('route_opened',4);

-- ── The agent enrollment read (platform to agent) ───────────────────────────────────────────────────────────────────
insert into atum_private.cloud_controllers(id,capacity) values ('45800000-0000-4000-8000-000000000010',10);
insert into atum.matrix_executors(id,owner,agent,device,operation_id,state)
  values ('45800000-0000-4000-8000-000000000011',current_setting('w.owner')::uuid,current_setting('w.a1')::uuid,'WORKX',gen_random_uuid(),'active');
insert into atum_private.cloud_enrollments(owner,agent,kind,executor,controller,request_id,request_hash,disclosure_version,state,trust)
  values (current_setting('w.owner')::uuid,current_setting('w.a1')::uuid,'cloud','45800000-0000-4000-8000-000000000011','45800000-0000-4000-8000-000000000010',gen_random_uuid(),repeat('d',64),1,'active','trusted');
insert into atum_private.agent_runtime(agent,owner,runtime,generation,computer,incarnation,image,home_root,credential_binding)
  values (current_setting('w.a1')::uuid,current_setting('w.owner')::uuid,'hermes',1,'45800000-0000-4000-8000-000000000001','45800000-0000-4000-8000-000000000002','hermes:test','/agents/w','opaque');
select atum.agent_runtime_host_register('45800000-0000-4000-8000-000000000001','45800000-0000-4000-8000-000000000002',repeat('a',64));
select set_config('w.cred',atum.agent_runtime_start('45800000-0000-4000-8000-000000000001','45800000-0000-4000-8000-000000000002',repeat('a',64),current_setting('w.a1')::uuid,'owner',1)->>'credential',true);
select pg_temp.carry(current_setting('w.a1')::uuid,7,pg_temp.now_ms(),pg_temp.now_ms()+3600000,4,pg_temp.sealed(3));
create temporary table enrol on commit drop as select atum.agent_runtime_work_enrollments(current_setting('w.cred')) r;
select is((select r->>'agent' from enrol),current_setting('w.a1'),'the read is for the credential''s own agent');
select is((select jsonb_array_length(r->'enrollments') from enrol),1,'one enrollment: this Mac');
select is((select r->'enrollments'->0->>'sealedGrant' from enrol),pg_temp.sealed(3),'the SEALED grant is returned (the Shell opens it)');
select is((select r->'enrollments'->0->'work'->>'workUrl' from enrol),'https://work-0123456789abcdef0123456789abcdef.atumplatform.com/agent/mcp','with the facts the agent needs');
select is((select r->'enrollments'->0->>'agentGeneration' from enrol),'7','and the generation, mint and expiry');
select is(pg_temp.err('select atum.agent_runtime_work_enrollments(''not-a-credential'')'),'P0001:runtime_credential_denied','a wrong credential is refused');
select is(pg_temp.err('select atum.agent_runtime_work_enrollments(null)'),'P0001:runtime_credential_denied','a missing credential is refused');
update atum_private.work_grants set expires_ms=pg_temp.now_ms()-1;
select is(atum.agent_runtime_work_enrollments(current_setting('w.cred'))->'enrollments','[]'::jsonb,'an expired grant is not handed out');
update atum_private.work_grants set expires_ms=pg_temp.now_ms()+3600000;
update atum_private.work_grants set route_epoch=3;
select is(atum.agent_runtime_work_enrollments(current_setting('w.cred'))->'enrollments','[]'::jsonb,'a grant older than the recorded route epoch is not handed out');
update atum_private.work_grants set route_epoch=4;
update atum_private.work_routes set route_state='closed';
select is(atum.agent_runtime_work_enrollments(current_setting('w.cred'))->'enrollments','[]'::jsonb,'a closed route hands out nothing');
update atum_private.work_routes set route_state='open';
update atum_private.work_agent_state set excluded=true where agent_principal=current_setting('w.a1')::uuid;
select is(atum.agent_runtime_work_enrollments(current_setting('w.cred'))->'enrollments','[]'::jsonb,'an agent removed from this Mac gets nothing');
update atum_private.work_agent_state set excluded=false where agent_principal=current_setting('w.a1')::uuid;
select is(jsonb_array_length(atum.agent_runtime_work_enrollments(current_setting('w.cred'))->'enrollments'),1,'restored');

-- ── Fix round: a revocation never disappears between pulls (finding 1) ─────────────────────────────────────────────
create function pg_temp.enrolled() returns jsonb language sql as $$ select atum.agent_runtime_work_enrollments(current_setting('w.cred'))->'enrollments' $$;
create function pg_temp.carry_ok(p_gen int,p_epoch int) returns text language sql as $$
  select pg_temp.err(format('select pg_temp.carry(%L,%s,%s,%s,%s)',current_setting('w.a1'),p_gen,pg_temp.now_ms(),pg_temp.now_ms()+3600000,p_epoch)) $$;
select is(jsonb_array_length(pg_temp.enrolled()),1,'setup: agent 1 holds a live grant on the open route (generation 7)');
-- the agent is suspended and restored before the Mac pulls again
update atum.principals set state='suspended' where id=current_setting('w.a1')::uuid;
update atum.principals set state='active' where id=current_setting('w.a1')::uuid;
select is((select count(*)::int from atum_private.work_grants where agent_principal=current_setting('w.a1')::uuid),0,'a suspension withdraws the grant in its own transaction, though it was undone before any pull');
select is(pg_temp.enrolled(),'[]'::jsonb,'... and after the restore the agent is handed nothing');
create temporary table pf1 on commit drop as select pg_temp.pull(8,4) p;
select is((select string_agg((c->>'kind')||':'||coalesce(c->>'scope','-'),',' order by (c->>'seq')::int) from pf1,jsonb_array_elements(p->'changes') c where c->>'agentPrincipal'=current_setting('w.a1')),
  'agent_removed:owner,agent_added:-','the next pull carries the removal AND the re-add, in that order (the cutoff survived the reactivation)');
select is(pg_temp.carry_ok(8,4),'P0001:matrix_denied:not_eligible','a grant carried before the Mac applied the cutoff is refused');
select pg_temp.ack(10,10,4);
select is(pg_temp.carry_ok(7,4),'PT409:matrix_conflict:stale_generation','after the cutoff, the generation the platform knew is closed: the old grant''s generation is refused');
select is(pg_temp.carry_ok(8,4),'no error','a fresh grant above it is accepted once the Mac applied the cutoff');
select is(jsonb_array_length(pg_temp.enrolled()),1,'... and is handed out');
-- eligibility is judged fresh on every enrollment read, whatever the triggers did
set local session_replication_role=replica; -- no trigger runs: the read alone must hold
update atum.principals set state='suspended' where id=current_setting('w.a1')::uuid;
select is(pg_temp.err('select pg_temp.enrolled()'),'no error','(a suspended agent''s credential still reads)');
select is(case when pg_temp.err('select pg_temp.enrolled()')='no error' then pg_temp.enrolled() else '[]'::jsonb end,'[]'::jsonb,'a suspended assistant is handed no grant even when no trigger ran: the read checks current eligibility');
update atum.principals set state='active' where id=current_setting('w.a1')::uuid;
set local session_replication_role=origin;
select is(jsonb_array_length(pg_temp.enrolled()),1,'(restored: the grant row was untouched, the read gate alone held it back)');
-- a retired assistant (agent 2: a default assistant is never retired)
savepoint f1_retire;
select pg_temp.carry(current_setting('w.a2')::uuid,1,pg_temp.now_ms(),pg_temp.now_ms()+3600000,4);
select is((select count(*)::int from atum_private.work_grants where agent_principal=current_setting('w.a2')::uuid),1,'setup: agent 2 holds a grant');
update atum.assistants set status='retired' where principal=current_setting('w.a2')::uuid;
select is((select count(*)::int from atum_private.work_sync_changes where kind='agent_removed' and scope='owner' and agent_principal=current_setting('w.a2')::uuid and seq>10),1,'retiring an assistant writes the removal');
select is((select count(*)::int from atum_private.work_grants where agent_principal=current_setting('w.a2')::uuid),0,'... and drops its grant');
rollback to savepoint f1_retire;
-- the owner suspended, then restored
savepoint f1_owner;
update atum.principals set state='suspended' where id=current_setting('w.owner')::uuid;
update atum.principals set state='active' where id=current_setting('w.owner')::uuid;
select is((select count(*)::int from atum_private.work_sync_changes where kind='agent_removed' and seq>10),2,'an owner suspension cuts off every announced agent on every Mac, whatever follows');
select is((select count(*)::int from atum_private.work_grants),0,'... and every grant');
rollback to savepoint f1_owner;
-- unannounced state is untouched: an agent the Mac was never told about leaves no removal
savepoint f1_unannounced;
update atum_private.work_agent_state set announced=false where agent_principal=current_setting('w.a2')::uuid;
update atum.principals set state='suspended' where id=current_setting('w.a2')::uuid;
select is((select count(*)::int from atum_private.work_sync_changes where kind='agent_removed' and agent_principal=current_setting('w.a2')::uuid and seq>10),0,'an agent the Mac was never told about gets no removal entry');
rollback to savepoint f1_unannounced;

-- ── Fix round: a native key rotation withdraws Work (finding 2) ─────────────────────────────────────────────────────
savepoint f2_rotate;
select is(jsonb_array_length(pg_temp.enrolled()),1,'setup: a live grant before the rotation');
update atum_private.device_services set enrollment_epoch=2 where device_service_id=current_setting('w.dev')::uuid;
select is((select count(*)::int from atum_private.work_grants),0,'a rotation of the native key withdraws every Work grant');
select is((select route_state from atum_private.work_routes),'closed','... closes the route');
select is(pg_temp.enrolled(),'[]'::jsonb,'... and the agent is handed nothing');
select is((select count(*)::int from atum_private.work_sync_changes where kind='agent_removed' and scope='owner' and seq>10),2,'... and writes a cutoff for every announced agent');
select is(atum_private.work_facts(current_setting('w.dev')::uuid),null,'... the Work block is withdrawn until the Mac enrolls again');
select is(pg_temp.carry_ok(9,4),'PT409:matrix_conflict:stale_enrollment','a grant is refused while the route is bound to the older enrollment epoch');
select is(pg_temp.event('route_opened',4)->>'routeState','closed','a reopen is ignored while the cutoff is unapplied and the Mac has not enrolled again');
select is(jsonb_array_length(pg_temp.pull(10,4)->'changes'),2,'before it enrolls again the Mac is told about no agent (only the cutoffs)');
select ok(pg_temp.enroll('{}',4)->'work' is not null,'the Mac enrolls again at the new native epoch: the block returns');
select is(pg_temp.carry_ok(9,4),'P0001:matrix_denied:route_closed','... but the route is still closed: a reopen needs the cutoff applied first');
create temporary table pf2 on commit drop as select pg_temp.pull(10,4) p;
select is((select string_agg(c->>'kind',',' order by (c->>'seq')::int) from pf2,jsonb_array_elements(p->'changes') c),'agent_removed,agent_removed,agent_added,agent_added','after enrolling again the agents are announced anew, after the two cutoffs');
select is(pg_temp.event('route_opened',4)->>'routeState','closed','a reopen before the Mac acknowledged the cutoff is still ignored');
select pg_temp.ack(14,14,4);
select is(pg_temp.event('route_opened',4)->>'routeState','open','after the cutoff is applied the Mac reports the route open and it opens');
select is(pg_temp.carry_ok(7,4),'PT409:matrix_conflict:stale_generation','the old generation is closed by the cutoff');
select is(pg_temp.carry_ok(9,4),'no error','a fresh grant at a newer generation is accepted');
select is(jsonb_array_length(pg_temp.enrolled()),1,'... and handed out again');
rollback to savepoint f2_rotate;

-- ── Fix round: replays and delays cannot undo a withdrawal (finding 3) ──────────────────────────────────────────────
create temporary table at_ on commit drop as select nextval('pg_temp.evat') o1,nextval('pg_temp.evat') c1,nextval('pg_temp.evat') o2,nextval('pg_temp.evat') o3;
select is(pg_temp.event('route_closed',5,null,null,(select c1 from at_))->>'routeState','closed','the Mac closes the route (its counter moves to 5)');
select is((select count(*)::int from atum_private.work_grants),0,'a close withdraws every grant');
select is(pg_temp.event('route_opened',5,null,null,(select o1 from at_))->>'routeState','closed','a delayed open (made before the close) does not reopen the route');
select is((select count(*)::int from atum_private.work_mac_events where applied is false),1,'... it is logged as not applied');
select is(pg_temp.event('route_closed',5,null,null,(select c1 from at_))->>'routeState','closed','a duplicate close is harmless');
select is(pg_temp.carry_ok(8,4),'P0001:matrix_denied:route_closed','a replay of the withdrawn grant is refused while the route is closed');
select is(pg_temp.event('route_opened',5,null,null,(select o2 from at_))->>'routeState','open','a later open reopens it');
select is(pg_temp.carry_ok(8,4),'PT409:matrix_conflict:stale_epoch','... and the withdrawn grant (the old epoch) still cannot be replayed');
select is(pg_temp.event('route_closed',5,null,null,(select c1 from at_))->>'routeState','open','a replayed older close does not close the route again');
select is(pg_temp.event('route_closed',5,null,null,(select o2 from at_))->>'routeState','closed','at equal order, a close beats an open');
select is(pg_temp.event('route_opened',5,null,null,(select o2 from at_))->>'routeState','closed','... and an open at that same order does not undo it');
select is(pg_temp.event('route_opened',5,null,null,(select o3 from at_))->>'routeState','open','a strictly later open does');
select is(pg_temp.err(format('select pg_temp.event(''route_opened'',5,null,null,%s)',pg_temp.now_ms()+3600000)),'P0001:matrix_invalid:invalid','an event time far in the future is invalid (it would pin the order)');
-- an agent's close
select is(pg_temp.carry_ok(9,5),'no error','a grant at generation 9, epoch 5');
select pg_temp.event('agent_closed',5,current_setting('w.a1')::uuid,9);
select is((select count(*)::int from atum_private.work_grants where agent_principal=current_setting('w.a1')::uuid),0,'the agent close withdraws the grant');
select is(pg_temp.carry_ok(9,5),'PT409:matrix_conflict:stale_generation','a replay of the withdrawn grant is refused: the close is kept as a generation');
select is(pg_temp.event('agent_closed',5,current_setting('w.a1')::uuid,9)->>'routeState','open','a duplicate agent close is harmless');
select pg_temp.event('agent_opened',5,current_setting('w.a1')::uuid,9);
select is(pg_temp.carry_ok(9,5),'PT409:matrix_conflict:stale_generation','a delayed open at the closed generation does not reopen the agent');
select is((select count(*)::int from atum_private.work_mac_events where applied is false and kind='agent_opened'),1,'... it is logged as not applied');
delete from atum_private.work_grants; -- the close does not live in the grant rows
select is(pg_temp.carry_ok(9,5),'PT409:matrix_conflict:stale_generation','the close holds with no grant row at all');
select pg_temp.event('agent_opened',5,current_setting('w.a1')::uuid,10);
select is(pg_temp.carry_ok(10,5),'no error','a valid newer transition (open at a generation above the close) lets a grant in');
select is((select generation from atum_private.work_agent_state where agent_principal=current_setting('w.a1')::uuid),10,'the generation moved forward');

-- ── Fix round 2: what agent_closed means, the reopen after a rotation, a strict event order ───────────────────────────
-- State here: the route is open at epoch 5; agent 1 holds a grant at generation 10 (generation 9 is closed).
-- Finding 2: an agent close names the last RETIRED generation. The Mac cuts generation 10 off and moves to 11.
savepoint r2_agent;
select pg_temp.event('agent_closed',5,current_setting('w.a1')::uuid,10);
select is((select count(*)::int from atum_private.work_grants where agent_principal=current_setting('w.a1')::uuid),0,'the close of the retired generation withdraws its grant');
select is(pg_temp.carry_ok(11,5),'no error','the replacement, at the next generation, is carried after the close (re-adding an agent never strands it)');
select pg_temp.event('agent_closed',5,current_setting('w.a1')::uuid,10); -- the same close delivered again, after the replacement was carried
select is((select agent_generation from atum_private.work_grants where agent_principal=current_setting('w.a1')::uuid),11,'a close that arrives after the replacement does not delete it');
select is(pg_temp.carry_ok(10,5),'PT409:matrix_conflict:stale_generation','the retired generation can never be carried again');
rollback to savepoint r2_agent;
savepoint r2_agent_order;
-- the carry beats the close: the replacement is stored first, the close of the generation it replaced comes second
select is(pg_temp.carry_ok(11,5),'no error','the replacement is carried first');
select pg_temp.event('agent_closed',5,current_setting('w.a1')::uuid,10);
select is((select agent_generation from atum_private.work_grants where agent_principal=current_setting('w.a1')::uuid),11,'the close of generation 10 leaves generation 11 alone');
select is(jsonb_array_length(pg_temp.enrolled()),1,'... and it is still handed out');
rollback to savepoint r2_agent_order;

-- Finding 3: a reopen the platform holds is the same message when it is sent again, and applies once the Mac enrolled and acknowledged.
savepoint r2_rotate;
update atum_private.device_services set enrollment_epoch=2 where device_service_id=current_setting('w.dev')::uuid;
create temporary table r2t on commit drop as select nextval('pg_temp.evat') t;
select is(pg_temp.event('route_opened',5,null,null,(select t from r2t))->>'routeState','closed','a reopen before the Mac enrolled again is held: the reply says closed');
select is(pg_temp.event('route_opened',5,null,null,(select t from r2t))->>'routeState','closed','the same reopen sent again is held again');
select is((select count(*)::int from atum_private.work_mac_events where kind='route_opened' and at_claimed=(select t from r2t) and not applied),1,'... and the held message is logged once, not once per attempt');
select ok(pg_temp.enroll('{}',5)->'work' is not null,'the Mac enrolls again');
select is(pg_temp.event('route_opened',5,null,null,(select t from r2t))->>'routeState','closed','still held until the Mac has acknowledged the cutoff');
select pg_temp.ack((select head_seq from atum_private.work_routes),(select head_seq from atum_private.work_routes),5);
select is(pg_temp.event('route_opened',5,null,null,(select t from r2t))->>'routeState','open','after the acknowledgement the SAME message (same time) opens the route');
select is(pg_temp.carry_ok(11,5),'no error','... and the grant, at a generation above the cutoff, is carried');
rollback to savepoint r2_rotate;

-- Finding 4: the Mac's event time is a persisted, strictly increasing counter; the platform orders on it and on nothing else.
savepoint r2_order;
create temporary table r2c on commit drop as select (select event_at from atum_private.work_routes) base;
select is(pg_temp.event('route_closed',5,null,null,(select base+1 from r2c))->>'routeState','closed','a close at base+1');
select is(pg_temp.event('route_opened',5,null,null,(select base+2 from r2c))->>'routeState','open','an open one tick later (not a time later) applies: a counter step is enough');
select is(pg_temp.event('route_closed',5,null,null,(select base+3 from r2c))->>'routeState','closed','a close at base+3');
select is(pg_temp.event('route_opened',5,null,null,(select base+3 from r2c))->>'routeState','closed','an open at the SAME time loses to the close (the Mac never makes one: its times never repeat)');
select is(pg_temp.event('route_opened',5,null,null,(select base+4 from r2c))->>'routeState','open','the next step opens');
select is(pg_temp.event('route_closed',5,null,null,pg_temp.now_ms()+30000)->>'routeState','closed','a counter that runs ahead of the clock within the skew bound is accepted');
select is(pg_temp.err(format('select pg_temp.event(''route_closed'',5,null,null,%s)',pg_temp.now_ms()+61000)),'P0001:matrix_invalid:invalid','... and one beyond it is invalid');
rollback to savepoint r2_order;

-- ── Device revocation, withdrawal and erasure ──────────────────────────────────────────────────────────────────────
select is(pg_temp.err(format('select atum.device_service_revoke(%L,%L)',current_setting('w.owner'),current_setting('w.dev'))),'no error','the owner revokes the Mac');
select is((select count(*)::int from atum_private.work_grants),0,'SQL withdrawal: a revoked device holds no grant, even with no Shell caller');
select is((select route_state from atum_private.work_routes),'closed','... and its Work route is closed');
select is(atum.agent_runtime_work_enrollments(current_setting('w.cred'))->'enrollments','[]'::jsonb,'... and the agent is handed nothing');
create temporary table page4 on commit drop as select pg_temp.pull(6,5) p;
select is((select c->>'kind' from page4,jsonb_array_elements(p->'changes') c order by (c->>'seq')::int desc limit 1),'device_revoked','the revoked Mac''s pull ends with device_revoked');
select is((select p->'entitled' from page4),'[]'::jsonb,'... with an empty entitled list');
select is(jsonb_array_length((select p->'changes' from page4) ) >= 1 and (select count(*)::int from atum_private.work_sync_changes where kind='device_revoked')=1,true,'device_revoked is logged exactly once');
select is((select count(*)::int from atum_private.work_sync_changes where kind='device_revoked'),1,'a second pull adds no second device_revoked');
select is(pg_temp.err('select pg_temp.event(''route_opened'',5)'),'P0001:matrix_denied:revoked','a revoked Mac cannot report that it opened');
select is(pg_temp.err('select pg_temp.event(''route_closed'',5)'),'no error','... but can report that it closed');
select is(pg_temp.err(format('select pg_temp.carry(%L,5,%s,%s,4)',current_setting('w.a1'),pg_temp.now_ms(),pg_temp.now_ms()+3600000)),'P0001:matrix_denied:revoked','a revoked Mac accepts no grant');
select is(pg_temp.err('select pg_temp.enroll(''{}'',4)'),'P0001:matrix_denied:revoked','a revoked Mac cannot re-enroll');
select is(atum.device_service_work_facts_list(current_setting('w.owner')::uuid),'{"work":{}}'::jsonb,'a revoked Mac has no facts');
delete from atum_private.agent_home_mac_executor_keys where device_service_id=current_setting('w.dev')::uuid; -- other features' rows; their own erasure handles them
delete from atum_private.device_services where device_service_id=current_setting('w.dev')::uuid;
select is((select count(*)::int from atum_private.work_routes)+(select count(*)::int from atum_private.work_sync_changes)+(select count(*)::int from atum_private.work_agent_state)
  +(select count(*)::int from atum_private.work_mac_events)+(select count(*)::int from atum_private.work_grants),0,'deleting the device (erasure) removes every Work row with it');

select * from finish();
rollback;
