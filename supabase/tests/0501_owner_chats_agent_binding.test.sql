\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir fixtures/0465_hermes_chats.seed.sql
-- The reused fixture carries CHATDEVICE on its executor. Exercise legacy first.
update atum_private.agent_runtime set runtime='controller' where agent=current_setting('ch.agent')::uuid;
create function pg_temp.owner_binding() returns jsonb language sql as $$
 select atum.owner_chats_agent_binding('https://chats.invalid','CHATAGENT','CHATDEVICE')
$$;
select is(pg_temp.owner_binding(),jsonb_build_object('owner',current_setting('ch.owner'),
 'agent',current_setting('ch.agent'),'issuer','https://chats.invalid',
 'masUser','CHATAGENT','ownerMasUser','CHATOWNER'),'personal agent returns exactly the reader identity');
select throws_ok($$select atum.owner_chats_agent_binding('https://chats.invalid','CHATOWNER','CHATDEVICE')$$,
 '42501','matrix_denied','human token subject refused');
select throws_ok($$select atum.owner_chats_agent_binding('https://foreign.invalid','CHATAGENT','CHATDEVICE')$$,
 '42501','matrix_denied','foreign issuer refused');
select throws_ok($$select atum.owner_chats_agent_binding('https://chats.invalid','UNKNOWN','CHATDEVICE')$$,
 '42501','matrix_denied','unknown subject refused');
select set_config('ch.owner_b',atum.matrix_resolve_principal('https://chats.invalid','CHATOWNERB')->>'principal',true);
select is(pg_temp.owner_binding()->>'owner',current_setting('ch.owner'),'owner A remains derived with owner B present');
select isnt(pg_temp.owner_binding()->>'owner',current_setting('ch.owner_b'),'agent A never yields owner B');
savepoint agent_suspended;
update atum.principals set state='suspended' where id=current_setting('ch.agent')::uuid;
select throws_ok($$select pg_temp.owner_binding()$$,'42501','matrix_denied','revoked/suspended agent refused');
rollback to savepoint agent_suspended;
savepoint assistant_retired;
-- Retirement is valid only for a non-default assistant. Savepoint restores the registry fields.
update atum.assistants set is_default=false,display_name='Retired fixture',status='retired' where principal=current_setting('ch.agent')::uuid;
select throws_ok($$select pg_temp.owner_binding()$$,'42501','matrix_denied','retired assistant refused');
rollback to savepoint assistant_retired;
savepoint owner_suspended;
update atum.principals set state='suspended' where id=current_setting('ch.owner')::uuid;
select throws_ok($$select pg_temp.owner_binding()$$,'42501','matrix_denied','inactive human owner refused');
rollback to savepoint owner_suspended;
savepoint organization_owner;
update atum.principals set kind='organization' where id=current_setting('ch.owner')::uuid;
select throws_ok($$select pg_temp.owner_binding()$$,'42501','matrix_denied','organization/shared owner refused even with assistant');
rollback to savepoint organization_owner;
select atum.matrix_human_user_record(current_setting('ch.owner')::uuid,
 'https://chats.invalid','CHATOWNER','@owner:chats.invalid');
-- Real company_ai provisioning pattern from 0321_company_ai_identity.test.sql.
select set_config('ch.company',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('ch.company')::uuid,'organization');
insert into atum_private.company_workspaces(principal,issuer,display_name,created_by,owner)
 values(current_setting('ch.company')::uuid,'https://chats.invalid','MCP test company',
 current_setting('ch.owner')::uuid,current_setting('ch.owner')::uuid);
insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at,admission_epoch)
 values(current_setting('ch.company')::uuid,current_setting('ch.owner')::uuid,'admin','active',
 current_setting('ch.owner')::uuid,clock_timestamp(),1);
insert into atum_private.cloud_controller_credentials(controller,digest)
 values('46500000-0000-4000-8000-000000000010',repeat('e',64));
select set_config('ch.work',atum.company_ai_assignment_work(
 '46500000-0000-4000-8000-000000000010',repeat('e',64),null)::text,true);
select atum.company_ai_identity_bound('46500000-0000-4000-8000-000000000010',repeat('e',64),
 current_setting('ch.company')::uuid,(current_setting('ch.work')::jsonb#>>'{_identityWork,0,agentPrincipal}')::uuid,
 (current_setting('ch.work')::jsonb#>>'{_identityWork,0,executorId}')::uuid,
 'https://chats.invalid','CHATCOMPANY','@company:chats.invalid');
select throws_ok($$select atum.owner_chats_agent_binding('https://chats.invalid','CHATCOMPANY','CHATDEVICE')$$,
 '42501','matrix_denied','company_ai subject refused');

-- Each authorization predicate gets a fixture that passes all other predicates.
select set_config('ch.agent_b',atum.matrix_assign_agent(current_setting('ch.owner_b')::uuid,
 'https://chats.invalid','CHATAGENTB','@agentb:chats.invalid')::text,true);
insert into atum.matrix_executors(id,owner,agent,device,operation_id,state) values
 (gen_random_uuid(),current_setting('ch.owner_b')::uuid,current_setting('ch.agent_b')::uuid,'CHATDEVICEB',gen_random_uuid(),'active');
select is(atum.owner_chats_agent_binding('https://chats.invalid','CHATAGENTB','CHATDEVICEB')->>'owner',
 current_setting('ch.owner_b'),'agent B binds only owner B');
select throws_ok($$select atum.owner_chats_agent_binding('https://chats.invalid','CHATAGENTB','CHATDEVICE')$$,
 '42501','matrix_denied','agent B cannot use agent A device');
select throws_ok($$select atum.owner_chats_agent_binding('https://chats.invalid','CHATAGENT','UNKNOWNDEVICE')$$,
 '42501','matrix_denied','unowned device refused');
savepoint human_agent;
update atum.principals set kind='human' where id=current_setting('ch.agent')::uuid;
select throws_ok($$select pg_temp.owner_binding()$$,'42501','matrix_denied','human with agent registry row refused');
rollback to savepoint human_agent;
savepoint wrong_assistant_owner;
-- Remove the seeded composite-FK dependent before injecting an inconsistent owner.
delete from atum_private.agent_sweep_state where agent=current_setting('ch.agent')::uuid;
-- Flush deferred fixture events before changing trigger state.
set constraints all immediate;
-- Fault injection bypasses the immutable-owner trigger only inside the rollback.
alter table atum.assistants disable trigger assistant_principal_owner_guard;
update atum.assistants set owner_principal=current_setting('ch.owner_b')::uuid,is_default=false,display_name='Owner mismatch fixture' where principal=current_setting('ch.agent')::uuid;
select throws_ok($$select pg_temp.owner_binding()$$,'42501','matrix_denied','mismatched assistant owner refused');
rollback to savepoint wrong_assistant_owner;
savepoint wrong_identity_issuer;
-- The company fixture recorded this FK-bound identity. Restore it on rollback.
delete from atum_private.human_matrix_users where principal=current_setting('ch.owner')::uuid;
update atum.principal_identities set issuer='https://foreign.invalid' where principal=current_setting('ch.owner')::uuid;
select throws_ok($$select pg_temp.owner_binding()$$,'42501','matrix_denied','owner identity at foreign issuer refused');
rollback to savepoint wrong_identity_issuer;
savepoint proxy_agent;
-- A real Matrix app installation supplies the proxy FK. Retain the assistant
-- and agent kind deliberately, so removing app_id alone would expose the corpus.
insert into atum.apps(id,slug,display_name,verification_tier)
 values('50000000-0000-4000-8000-000000000001','mcp-proxy-test','MCP proxy','unverified');
insert into atum.app_versions(id,app_id,version,runtime_kind,protocol_version,config_digest,
 status,conformance_status,conformance_evidence_digest) values
 ('50000000-0000-4000-8000-000000000002','50000000-0000-4000-8000-000000000001',
 '1.0.0','internal',2,repeat('1',64),'approved','passed',repeat('2',64));
update atum.apps set active_version_id='50000000-0000-4000-8000-000000000002',status='active'
 where id='50000000-0000-4000-8000-000000000001';
select set_config('ch.proxy_installation',(select installation_id::text from atum.matrix_app_installation(
 current_setting('ch.owner')::uuid,'50000000-0000-4000-8000-000000000001')),true);
update atum.matrix_agents set app_id='50000000-0000-4000-8000-000000000001',
 installation_id=current_setting('ch.proxy_installation')::uuid where principal=current_setting('ch.agent')::uuid;
select throws_ok($$select pg_temp.owner_binding()$$,'42501','matrix_denied','app proxy with canonical assistant refused');
rollback to savepoint proxy_agent;
savepoint revoked_executor;
update atum.matrix_executors set state='revoked' where agent=current_setting('ch.agent')::uuid;
select throws_ok($$select pg_temp.owner_binding()$$,'42501','matrix_denied','revoked executor refused');
rollback to savepoint revoked_executor;
savepoint stopped_controller;
update atum_private.agent_runtime set desired='stopped' where agent=current_setting('ch.agent')::uuid;
select throws_ok($$select pg_temp.owner_binding()$$,'42501','matrix_denied','stopped controller refused');
rollback to savepoint stopped_controller;
savepoint hermes_runtime;
update atum_private.agent_runtime set runtime='hermes' where agent=current_setting('ch.agent')::uuid;
-- 0510: an S2 Hermes runtime (active/running, on a computer, trusted enrollment) binds without a placement.
select is(pg_temp.owner_binding()->>'owner',current_setting('ch.owner'),'S2 Hermes runtime without placement binds (0510)');
savepoint s2_unenrolled;
update atum_private.cloud_enrollments set state='revoked' where agent=current_setting('ch.agent')::uuid;
select throws_ok($$select pg_temp.owner_binding()$$,'42501','matrix_denied','S2 Hermes without a trusted enrollment refused');
rollback to savepoint s2_unenrolled;
savepoint s2_stopped;
update atum_private.agent_runtime set desired='stopped' where agent=current_setting('ch.agent')::uuid;
select throws_ok($$select pg_temp.owner_binding()$$,'42501','matrix_denied','stopped S2 Hermes runtime refused');
rollback to savepoint s2_stopped;
savepoint s2_moving;
update atum_private.agent_runtime set state='moving',handover=gen_random_uuid(),target_runtime='controller'
 where agent=current_setting('ch.agent')::uuid;
select throws_ok($$select pg_temp.owner_binding()$$,'42501','matrix_denied','moving S2 Hermes runtime refused');
rollback to savepoint s2_moving;
select throws_ok($$select atum.owner_chats_agent_binding('https://chats.invalid','CHATAGENT','')$$,
 '42501','matrix_denied','S2 Hermes with empty device refused');
-- Remove the trusted enrollment so the remaining assertions exercise the placement path alone.
update atum_private.cloud_enrollments set state='revoked' where agent=current_setting('ch.agent')::uuid;
insert into atum_private.agent_runtime_placement_hosts(computer,capacity,enabled,image,home_root,credential_binding)
 values('46500000-0000-4000-8000-000000000003',10,true,'hermes:test','/agents','opaque');
insert into atum_private.agent_runtime_placements(agent,owner,computer,disclosure_version,state,session_id,sealed_session,session_expires_at)
 values(current_setting('ch.agent')::uuid,current_setting('ch.owner')::uuid,
 '46500000-0000-4000-8000-000000000003',1,'active','CHATSESSION','sealed-fixture',clock_timestamp()+interval '1 hour');
create function pg_temp.hermes_binding() returns jsonb language sql as $$
 select atum.owner_chats_agent_binding('https://chats.invalid','CHATAGENT',
 'ATUM_HERMES_'||replace(current_setting('ch.agent'),'-',''))
$$;
select is(pg_temp.hermes_binding()->>'owner',current_setting('ch.owner'),'Hermes signup device binds live placement');
-- S2 moves mint ATUM_S2_<agent hex prefix> (live evidence: ATUM_S2_582BABD3CCA946DDA5E1).
select is(atum.owner_chats_agent_binding('https://chats.invalid','CHATAGENT','ATUM_S2_582BABD3CCA946DDA5E1')->>'owner',
 current_setting('ch.owner'),'S2 move device id shape binds the live Hermes runtime');
select throws_ok($$select atum.owner_chats_agent_binding('https://chats.invalid','CHATAGENT','')$$,
 '42501','matrix_denied','empty device refused');
select throws_ok($$select atum.owner_chats_agent_binding('https://chats.invalid','CHATAGENTB','ATUM_S2_582BABD3CCA946DDA5E1')$$,
 '42501','matrix_denied','owner B agent cannot bind with an S2 device id: no live Hermes runtime of its own');
savepoint wrong_runtime_kind;
update atum_private.agent_runtime set runtime='controller' where agent=current_setting('ch.agent')::uuid;
select throws_ok($$select pg_temp.hermes_binding()$$,'42501','matrix_denied','placement alone cannot authorize controller runtime');
rollback to savepoint wrong_runtime_kind;
-- Hermes binding is device-agnostic; moves end old executor sessions, so a still-valid old token binds
-- only while the Hermes runtime and placement are live (refused below once moving/revoked/expired).
select is(pg_temp.owner_binding()->>'owner',current_setting('ch.owner'),'old executor device binds only through the live Hermes runtime');
savepoint moving_hermes_runtime;
update atum_private.agent_runtime set state='moving',handover=gen_random_uuid(),target_runtime='controller'
 where agent=current_setting('ch.agent')::uuid;
select throws_ok($$select pg_temp.hermes_binding()$$,'42501','matrix_denied','moving runtime refused');
rollback to savepoint moving_hermes_runtime;
update atum_private.agent_runtime_placements set state='revoked' where agent=current_setting('ch.agent')::uuid;
select throws_ok($$select pg_temp.hermes_binding()$$,'42501','matrix_denied','revoked placement refused');
update atum_private.agent_runtime_placements set state='active',session_expires_at=clock_timestamp()-interval '1 minute'
 where agent=current_setting('ch.agent')::uuid;
select throws_ok($$select pg_temp.hermes_binding()$$,'42501','matrix_denied','expired placement session refused');
update atum_private.agent_runtime_placements set session_expires_at=clock_timestamp()+interval '1 hour'
 where agent=current_setting('ch.agent')::uuid;
update atum_private.agent_runtime set desired='stopped' where agent=current_setting('ch.agent')::uuid;
select throws_ok($$select pg_temp.hermes_binding()$$,'42501','matrix_denied','stopped Hermes runtime refused');
rollback to savepoint hermes_runtime;
select ok(has_function_privilege('service_role','atum.owner_chats_agent_binding(text,text,text)','EXECUTE'),'service role admitted');
select ok(not has_function_privilege('anon','atum.owner_chats_agent_binding(text,text,text)','EXECUTE'),'anon cannot execute');
select ok(not has_function_privilege('authenticated','atum.owner_chats_agent_binding(text,text,text)','EXECUTE'),'authenticated cannot execute');
select is((select proconfig::text from pg_proc where oid='atum.owner_chats_agent_binding(text,text,text)'::regprocedure),
 '{"search_path=pg_catalog, pg_temp"}','fixed safe search path');
select * from finish();
rollback;
