\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir fixtures/0465_hermes_chats.seed.sql
create function pg_temp.refusal() returns text language sql as $$
 select atum_private.agent_runtime_google_refusal(current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid) $$;
select is(pg_temp.refusal(),'not_eligible','missing runtime attestation refuses Google');
insert into atum_private.google_model_routes values(repeat('a',64),'http://127.0.0.1:18793/v1',array['test_protected'],true);
insert into atum_private.agent_runtime_google_fences
 select agent,owner,generation,computer,incarnation,image,repeat('a',64),'http://127.0.0.1:18793/v1',true,true,now()+interval '1 hour'
 from atum_private.agent_runtime where agent=current_setting('ch.agent')::uuid;
select is(pg_temp.refusal(),'not_eligible','route provider without policy refuses');
insert into atum_private.provider_connection_policy values('test_protected','allowed','allowed','synthetic test only',current_date);
select is(pg_temp.refusal(),null,'approved attested runtime can use Google');
insert into atum_private.google_connections(owner,revision,state,refresh_ciphertext,key_version,scopes,connected_at)
 values(current_setting('ch.owner')::uuid,1,'ready','v1.'||repeat('a',16)||'.'||repeat('b',22)||'.'||repeat('c',24),1,array[
  'openid','https://www.googleapis.com/auth/userinfo.email','https://www.googleapis.com/auth/gmail.readonly','https://www.googleapis.com/auth/gmail.send',
  'https://www.googleapis.com/auth/calendar.calendarlist.readonly','https://www.googleapis.com/auth/calendar.events','https://www.googleapis.com/auth/drive.readonly',
  'https://www.googleapis.com/auth/gmail.modify','https://www.googleapis.com/auth/calendar','https://www.googleapis.com/auth/drive',
  'https://www.googleapis.com/auth/contacts.readonly','https://www.googleapis.com/auth/spreadsheets','https://www.googleapis.com/auth/documents'],now());
select is(atum.agent_runtime_google_prepare(current_setting('ch.credential'))->>'revision','1','approved runtime prepare succeeds');
select ok(atum.agent_runtime_google_confirm(current_setting('ch.credential'),1),'approved runtime confirm succeeds');

select atum.provider_oauth_connect(current_setting('ch.owner')::uuid,'v1.'||repeat('a',16)||'.'||repeat('b',22)||'.'||repeat('c',24),1,now()+interval '1 hour',3600);
select is(pg_temp.refusal(),null,'unchecked ChatGPT connection does not disable protected runtime Google');
update atum_private.provider_connection_policy set google_data='not_allowed' where provider='openai_codex';
select is(pg_temp.refusal(),null,'forbidden unrelated subscription still does not disable protected runtime');
update atum_private.google_model_routes set providers=array['test_protected','openai_codex'];
select is(pg_temp.refusal(),'not_eligible','reachable forbidden fallback refuses');
update atum_private.google_model_routes set providers=array['test_protected'];
update atum_private.provider_connection_policy set google_data='unchecked' where provider='test_protected';
select is(pg_temp.refusal(),'not_eligible','approved route policy revoked refuses immediately');
select ok(not atum.agent_runtime_google_confirm(current_setting('ch.credential'),1),'policy change between prepare and confirm prevents token delivery');
update atum_private.provider_connection_policy set google_data='allowed' where provider='test_protected';
update atum_private.agent_runtime_google_fences set generation=generation+1;
select is(pg_temp.refusal(),'not_eligible','stale generation refuses');
update atum_private.agent_runtime_google_fences set generation=generation-1,route_url='http://127.0.0.1:1/v1';
select is(pg_temp.refusal(),'not_eligible','route mismatch refuses');
update atum_private.agent_runtime_google_fences set route_url='http://127.0.0.1:18793/v1',verified_until=now()-interval '1 second';
select is(pg_temp.refusal(),'not_eligible','expired launch evidence refuses');
update atum_private.agent_runtime_google_fences set verified_until=now()+interval '1 hour';
insert into atum_private.agent_source_gates(owner,revision,gates,last_request,last_request_hash)
 values(current_setting('ch.owner')::uuid,1,atum_private.agent_source_gate_default()||'{"google":false}',gen_random_uuid(),repeat('e',64));
select is(pg_temp.refusal(),'not_eligible','owner source gate still applies');
update atum_private.agent_source_gates set gates=atum_private.agent_source_gate_default();
select is(pg_temp.refusal(),null,'source gate restored permits approved runtime');
select ok(not has_table_privilege('service_role','atum_private.agent_runtime_google_fences','INSERT'), 'Shell cannot self-attest a runtime');
select ok(not has_table_privilege('authenticated','atum_private.google_model_routes','INSERT'), 'client cannot approve a route');
select * from finish();
rollback;
