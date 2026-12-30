\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir fixtures/0465_hermes_chats.seed.sql

-- A newly hired sibling and another human share the host, never the connection.
select set_config('c2.sibling',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('c2.sibling')::uuid,'agent');
insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user)
 values(current_setting('ch.owner')::uuid,current_setting('c2.sibling')::uuid,'https://chats.invalid','NEWSIBLING','@sibling:chats.invalid');
insert into atum.assistants(owner_principal,principal,identity_id,display_name,is_default)
 values(current_setting('ch.owner')::uuid,current_setting('c2.sibling')::uuid,gen_random_uuid(),'New sibling',false);
select set_config('c2.other',atum.matrix_resolve_principal('https://chats.invalid','OTHEROWNER')->>'principal',true);
insert into atum_private.agent_runtime(agent,owner,runtime,generation,computer,incarnation,image,home_root,credential_binding)
 values(current_setting('c2.sibling')::uuid,current_setting('ch.owner')::uuid,'hermes',1,
 '46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004','hermes:test','/agents/sibling','opaque');

insert into atum_private.google_connections(owner,revision,state,refresh_ciphertext,key_version,scopes,connected_at)
 values(current_setting('ch.owner')::uuid,1,'ready','v1.'||repeat('a',16)||'.'||repeat('b',22)||'.'||repeat('c',24),1,array[
  'openid','https://www.googleapis.com/auth/userinfo.email','https://www.googleapis.com/auth/gmail.readonly',
  'https://www.googleapis.com/auth/gmail.send','https://www.googleapis.com/auth/calendar.calendarlist.readonly',
  'https://www.googleapis.com/auth/calendar.events','https://www.googleapis.com/auth/drive.readonly',
  'https://www.googleapis.com/auth/gmail.modify','https://www.googleapis.com/auth/calendar','https://www.googleapis.com/auth/drive',
  'https://www.googleapis.com/auth/contacts.readonly','https://www.googleapis.com/auth/spreadsheets','https://www.googleapis.com/auth/documents'],now());
insert into atum_private.provider_connections(owner,provider,revision,state,secret_ciphertext,key_version,connected_at)
 values(current_setting('ch.owner')::uuid,'opencode_go',1,'connected','v1.'||repeat('a',16)||'.'||repeat('b',22)||'.'||repeat('c',24),1,now());
insert into atum_private.matrix_subscription_model_choices(owner,agent,provider,model,effort,connection_revision)
 values(current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,'opencode_go','deepseek-v4-flash','medium',1);
insert into atum_private.google_agent_latches(agent,owner,source,latched_at,request_id,native_protected)
 values(current_setting('ch.agent')::uuid,current_setting('ch.owner')::uuid,'token',now(),gen_random_uuid(),true);

-- The native harness can replay up to 0537 and apply 0538 on the populated state.
\if :{?c2_migration}
\i :c2_migration
\endif

create function pg_temp.prepare(agent uuid, owner uuid default current_setting('ch.owner')::uuid)
returns jsonb language sql as $$ select atum.google_mcp_prepare(owner,agent,gen_random_uuid()) $$;
create function pg_temp.model() returns jsonb language sql as $$
 select atum.host_model_selection('46500000-0000-4000-8000-000000000003',
 '46500000-0000-4000-8000-000000000004',repeat('a',64),
 current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,1)
$$;
select is(pg_temp.prepare(current_setting('ch.agent')::uuid)->>'revision','1','agent on an unchecked provider can mint');
select is(pg_temp.prepare(current_setting('c2.sibling')::uuid)->>'agentPrincipal',current_setting('c2.sibling'),
 'newly hired agent without a route witness mints on the same account connection');
select is(atum.agent_runtime_google_prepare(current_setting('ch.credential'))->>'revision','1',
 'binding-authenticated legacy mint honors the same account connection');
select is(pg_temp.model(),jsonb_build_object('provider','opencode-go','model','deepseek-v4-flash','effort','medium'),
 'a pre-existing protected latch cannot pin a live provider choice before or after Google');
select ok(not exists(select 1 from atum_private.google_agent_latches where agent=current_setting('c2.sibling')::uuid),
 'native ingress does not create a route latch for a new agent');
select ok(atum.google_mcp_confirm(current_setting('ch.owner')::uuid,current_setting('c2.sibling')::uuid,1),
 'confirm validates the current account revision');
select ok(not atum.google_mcp_confirm(current_setting('ch.owner')::uuid,current_setting('c2.sibling')::uuid,2),
 'a different connection revision cannot confirm');
select throws_ok($$select pg_temp.prepare(current_setting('ch.agent')::uuid,current_setting('c2.other')::uuid)$$,
 '42501','matrix_denied','a foreign owner cannot mint for this agent');
select throws_ok($$select atum.host_model_selection('46500000-0000-4000-8000-000000000003',
 '46500000-0000-4000-8000-000000000004',repeat('a',64),
 current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,1,'video_generate')$$,
 '42501','video_consent_required','video generation still checks separate consent');

insert into atum_private.agent_source_gates(owner,revision,gates,last_request,last_request_hash)
 values(current_setting('ch.owner')::uuid,1,atum_private.agent_source_gate_default()||'{"google":false}',gen_random_uuid(),repeat('e',64));
select throws_ok($$select pg_temp.prepare(current_setting('ch.agent')::uuid)$$,'42501','matrix_denied','account can still turn off Google');
select ok(not atum.google_mcp_confirm(current_setting('ch.owner')::uuid,current_setting('c2.sibling')::uuid,1),
 'source gate revocation closes confirm for the sibling too');
update atum_private.agent_source_gates set gates=atum_private.agent_source_gate_default() where owner=current_setting('ch.owner')::uuid;
delete from atum_private.google_connections where owner=current_setting('ch.owner')::uuid;
select throws_ok($$select pg_temp.prepare(current_setting('c2.sibling')::uuid)$$,
 'P0001','matrix_denied','disconnected accounts cannot mint');
select ok(not has_function_privilege('authenticated','atum_private.google_data_allowed(uuid,text)','EXECUTE'),
 'the policy seam stays private');
select * from finish();
rollback;
