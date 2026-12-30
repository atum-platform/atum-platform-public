begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir fixtures/0467_company_host.seed.sql
-- BEGIN shared native bridge fixture (also run by test_company_brain_database.py).
create function pg_temp.g(k text) returns uuid language sql as $$select current_setting('d0.'||k)::uuid$$;
update atum_private.company_funding_policy set task_limit=1000,company_daily_limit_micro_protons=500000,
  requester_daily_limit_micro_protons=300000 where company=pg_temp.g('company');
select ledger._topup(pg_temp.g('company'),100000,'brain wallet','brain-wallet',atum_private.company_ledger_accounts(pg_temp.g('company')));
insert into atum_private.company_s2_markers(marker) values ('g1'),('b0');
insert into atum_private.company_s2_policy(company,shared,pairs,brain,model_alias)
  values(pg_temp.g('company'),true,true,true,'nguyet-thuc');
insert into atum_private.company_runtime_cutovers(company,agent,kind,executor,state,partition_channel,partition_room,inventory,retained_digest)
  select company,agent,'company',executor,'serving',pg_temp.g('channel'),room,'{}',repeat('a',64)
  from atum_private.company_ai_agents a join atum_private.company_channel_rooms r using(company)
  where agent=pg_temp.g('agent') and channel=pg_temp.g('channel');
insert into atum_private.company_runtime_cutovers(company,agent,kind,executor,state,member,membership_incarnation,partition_room,inventory,retained_digest)
  select company,agent,'member',executor,'serving',member,membership_incarnation,room,'{}',repeat('a',64)
  from atum_private.company_private_cos_bindings where agent=pg_temp.g('pair');
-- The legacy enrollment is revoked after a serving 0655 cutover.
update atum_private.cloud_enrollments set state='revoked',trust='recovery_needed' where owner=pg_temp.g('company');
insert into atum_private.company_drive_spaces(company,state,space_id,root_resource,quota_bytes)
  values(pg_temp.g('company'),'active','brain-test','{"storage":"s","space":"p","opaque":"o"}',1048576)
  on conflict(company) do update set state='active',space_id=excluded.space_id,root_resource=excluded.root_resource,quota_bytes=1048576;
insert into atum_private.company_s2_release(plugin_revision) values ('brain-test');
select set_config('d0.host',computer::text,false),set_config('d0.inc',incarnation::text,false)
  from atum_private.agent_runtime where agent=pg_temp.g('agent');
select set_config('d0.other',gen_random_uuid()::text,false),set_config('d0.otherinc',gen_random_uuid()::text,false);
select atum.agent_runtime_host_register(pg_temp.g('other'),pg_temp.g('otherinc'),encode(sha256('d0-host-secret'::bytea),'hex'));
-- Generated top-level key sets from fixtures/company-brain/results. The real
-- dispatcher separately validates every nested result against the files.
create function pg_temp.host(op text,args jsonb default '{}',other_host boolean default false) returns jsonb language plpgsql as $$
declare response jsonb;
begin
  response:=atum.host_company_brain(pg_temp.g(case when other_host then 'other' else 'host' end),
    pg_temp.g(case when other_host then 'otherinc' else 'inc' end),encode(sha256('d0-host-secret'::bytea),'hex'),
    case when op<>'obligations' then pg_temp.g('company') end,op,args);
  if (select array_agg(k order by k collate "C") from jsonb_object_keys(response) k) is distinct from (case op
    when 'check' then array['bindingGeneration', 'files', 'indexRevision', 'manifestFresh', 'manifestRevision', 'resetPending', 'restrictionEpoch', 'state']
    when 'context_reset_poll' then array['contextEpoch', 'pending']
    when 'context_reset_report' then array['cleared', 'contextEpoch', 'pending']
    when 'grant' then array['expiresIn', 'grant', 'sha256', 'size']
    when 'index_commit' then array['indexRevision']
    when 'obligations' then array['companies', 'next']
    when 'plan' then array['bindingGeneration', 'files', 'indexRevision', 'manifestRevision', 'next', 'restrictionEpoch']
    when 'ready' then array['state']
    when 'record_retrieval' then array['released']
    when 'retired_reset_poll' then array['resets']
    when 'retired_reset_report' then array['cleared', 'contextEpoch', 'pending', 'waiting']
    when 'site' then array['agents', 'bindingGeneration', 'company', 'computer', 'operations', 'ports', 'schemaVersion', 'source', 'state']
    when 'withdraw_ack' then array['state']
  end) then raise exception 'unexpected keys for %',op; end if;
  return response;
end $$;
create function pg_temp.health() returns jsonb language sql as $$
  select atum.company_s2_health_report('d0-company-runtime',jsonb_build_object('schemaVersion',1,'healthy',true,
    'pluginRevision','brain-test','imageLabel',true,'joinedRooms',jsonb_build_array(partition_room),
    'pendingInvites','[]'::jsonb,'containerStartedAt',clock_timestamp()))
    from atum_private.company_runtime_cutovers where agent=pg_temp.g('agent') $$;
select pg_temp.health();
-- END shared native bridge fixture
select ok(to_regprocedure('atum.host_company_brain(uuid,uuid,text,uuid,text,jsonb)') is not null,'exact bridge signature');
select is((select count(*) from pg_class where relnamespace='atum_private'::regnamespace and relkind='r'
  and relname like 'company\_brain\_%' and relrowsecurity and not exists
    (select from pg_policies where schemaname='atum_private' and tablename=relname)
  and not exists(select from unnest(array['anon','authenticated','service_role']) u
    where has_table_privilege(u,oid,'select,insert,update,delete,truncate,references,trigger'))),6::bigint,'all private, RLS, no grants');
select is((select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace
  cross join unnest(array['public','anon','authenticated','service_role','atum_drive_ingress']) u
  where n.nspname in ('atum','atum_private') and (proname like 'company\_brain\_%' or proname='host_company_brain')
    and (not prosecdef or has_function_privilege(u,p.oid,'execute') is distinct from
      case when proname in ('company_brain_provision','company_brain_withdraw','company_brain_status') then u='service_role'
           when proname in ('company_brain_scan_claim','company_brain_scan_guard','company_brain_manifest_observe','company_brain_read_check')
             then u='atum_drive_ingress' else false end)),0::bigint,'exact role split across the catalog');
select ok(exists(select from pg_trigger where tgname='company_brain_policy_prelock' and tgtype=19
  and tgrelid='atum_private.company_s2_policy'::regclass),'BEFORE UPDATE policy prelock');
select matches(prosrc,'order by c.agent for update.*order by t.id for update.*company_s2_context_advance.*insert into atum_private.company_brain_context_resets',
  'global lock order') from pg_proc where proname='company_brain_reset_readers';
select throws_ok($$select atum_private.company_brain_reset_readers(pg_temp.g('company'),array[pg_temp.g('agent')])$$,
  'P0001','brain_reset_mismatch','missing ledger is never skipped');
select throws_ok($$select atum.company_brain_withdraw(pg_temp.g('company'),'none')$$,'P0001','brain_not_ready');
select is(pg_temp.host('context_reset_poll',jsonb_build_object('agent',pg_temp.g('agent'),'generation',1)),
  '{"pending":false,"contextEpoch":null}'::jsonb,'poll before instance');
select is(atum.company_brain_provision(pg_temp.g('company'),pg_temp.g('host'))->'ports',
  '{"edge":33000,"native":34000}'::jsonb,'port allocation');
select throws_ok($$select atum.company_brain_provision(pg_temp.g('company'),pg_temp.g('host'))$$,'P0001','brain_not_ready');
select throws_ok($$select pg_temp.host('ready','{"bindingGeneration":1,"ports":{}}')$$,'P0001','brain_not_ready');
select is(pg_temp.host('ready','{"bindingGeneration":1,"ports":{"edge":33000,"native":34000}}'),'{"state":"active"}'::jsonb);
select throws_ok($$select pg_temp.host('ready','{"bindingGeneration":1,"ports":{"edge":33000,"native":34000}}')$$,'P0001','brain_not_ready');
select throws_ok($$select atum.company_brain_read_check(null,null,null)$$,'P0001','brain_read_denied');
create function pg_temp.observe(cl uuid,entries jsonb,gone jsonb default '[]') returns jsonb language sql as $$
  select atum.company_brain_manifest_observe(pg_temp.g('company'),cl,true,entries,gone,true) $$;
select throws_ok($$select pg_temp.observe(null,'[]')$$,'P0001','brain_scan_superseded');
select throws_ok($$select atum.company_brain_scan_guard(pg_temp.g('company'),null)$$,'P0001','brain_scan_superseded');
select set_config('d0.stale',atum.company_brain_scan_claim()->>'claim',false);
select throws_ok($$update atum_private.company_brain_instances set scan_lease_until=null$$,'23514',null,'claim requires a lease');
update atum_private.company_brain_instances set scan_lease_until=clock_timestamp()-interval '1 second';
select throws_ok($$select pg_temp.observe(pg_temp.g('stale'),'[]')$$,'P0001','brain_scan_superseded');
select ok((select observed_at is null from atum_private.company_brain_instances),'late claim cannot refresh');
select set_config('d0.claim',atum.company_brain_scan_claim()->>'claim',false);
select is(atum.company_brain_scan_guard(pg_temp.g('company'),pg_temp.g('claim'))->>'spaceId','brain-test');
select set_config('d0.entries',jsonb_build_array(jsonb_build_object('resource','r','path','a.md','size',61440,
    'etag','a','sha256',repeat('a',64)))::text,false);
select is(pg_temp.observe(pg_temp.g('claim'),current_setting('d0.entries')::jsonb),'{"accepted":true,"advanced":true}'::jsonb);
select throws_ok($$select pg_temp.observe(pg_temp.g('claim'),'[]')$$,'P0001','brain_scan_superseded');
select throws_ok($$select pg_temp.observe(pg_temp.g('stale'),'[]')$$,'P0001','brain_scan_superseded','stale missing listing');
select set_config('d0.file',pg_temp.host('plan','{"after":null}')#>>'{files,0,fileId}',false);
select set_config('d0.grant',pg_temp.host('grant',jsonb_build_object('revision',1,'fileId',pg_temp.g('file')))->>'grant',false);
select is(atum.company_brain_read_check(pg_temp.g('grant'),pg_temp.g('file'),1)->>'path','Shared/a.md');
select throws_ok($$select atum.company_brain_read_check(pg_temp.g('grant'),pg_temp.g('file'),1)$$,'P0001','brain_read_denied');
select is(pg_temp.host('index_commit',jsonb_build_object('bindingGeneration',1,'revision',1,'fileId',pg_temp.g('file'),
  'sha256',repeat('a',64))),'{"indexRevision":1}'::jsonb);
select set_config('d0.observed',(select observed_at::text from atum_private.company_brain_instances),false);
select is(atum.company_brain_manifest_observe(pg_temp.g('company'),(atum.company_brain_scan_claim()->>'claim')::uuid,
  false,'[]','[]',false,'scan_timeout'),'{"accepted":true,"advanced":false}'::jsonb,'incomplete scan');
select is((select observed_at::text from atum_private.company_brain_instances),current_setting('d0.observed'),'no false refresh');
update atum_private.company_brain_instances set scan_due_at=clock_timestamp();
select set_config('d0.reader',(pg_temp.host('site')#>'{agents,0,binding}')::text,false);
select is(pg_temp.host('check',jsonb_build_object('binding',current_setting('d0.reader')::jsonb,'fileIds',array[pg_temp.g('file')]))
  #>>'{files,0,indexRevision}','1','binding and indexed file');
create function pg_temp.read_file() returns jsonb language sql as $$
  select pg_temp.host('record_retrieval',jsonb_build_object('binding',current_setting('d0.reader')::jsonb,
    'request',gen_random_uuid(),'bindingGeneration',1,'restrictionEpoch',0,'hits',jsonb_build_array(
    jsonb_build_object('fileId',pg_temp.g('file'),'revision',1,'indexRevision',1,'sha256',repeat('a',64))))) $$;
select is(pg_temp.read_file(),jsonb_build_object('released',array[pg_temp.g('file')]),'only released');
select set_config('d0.stale',atum.company_brain_scan_claim()->>'claim',false);
update atum_private.company_brain_instances set scan_lease_until=clock_timestamp()-interval '1 second';
select set_config('d0.claim',atum.company_brain_scan_claim()->>'claim',false);
select throws_ok($$select pg_temp.observe(pg_temp.g('claim'),'[]')$$,'P0001','brain_scan_invalid','unaccounted current resource');
select pg_temp.observe(pg_temp.g('claim'),'[]','[{"resource":"r","reason":"ineligible"}]');
select throws_ok($$select pg_temp.observe(pg_temp.g('stale'),current_setting('d0.entries')::jsonb)$$,'P0001','brain_scan_superseded','no resurrection');
select throws_ok($$select pg_temp.read_file()$$,'P0001','restriction_epoch_mismatch');
select is((select files#>>'{0,reason}' from atum_private.company_brain_restrictions),'ineligible');
select is(atum.company_brain_status(pg_temp.g('company'))->>'pendingPurges','1','withdrawn binding remains to purge');
select is(pg_temp.host('index_commit',jsonb_build_object('bindingGeneration',1,'revision',null,'fileId',pg_temp.g('file'),
  'sha256',null)),'{"indexRevision":2}'::jsonb,'purge clears the indexed mapping');
select is(pg_temp.host('plan')->'files','[]'::jsonb,'purged withdrawal absent from plan');
select is(pg_temp.health()->>'restartPending','true','later start cannot clear busy');
select throws_ok($$select pg_temp.host('retired_reset_report',jsonb_build_object('agent',pg_temp.g('agent'),'generation',1))$$,
  'P0001','brain_reset_mismatch','eligible reader cannot use cleanup');
savepoint launch;
select is(pg_temp.host('context_reset_report',jsonb_build_object('agent',pg_temp.g('agent'),'generation',1,'contextEpoch',1,
  'evidence',jsonb_build_object('container','absent','observedAt',clock_timestamp(),'removed','[]'::jsonb,'kept','[]'::jsonb))),
  '{"cleared":true,"pending":false,"contextEpoch":null}'::jsonb,'launch path clears exact obligation');
select is(pg_temp.health()->>'restartPending','false','native start can now clear busy');
rollback to launch;
update atum_private.company_ai_agents set enabled=false where company=pg_temp.g('company');
select is(pg_temp.host('obligations'),jsonb_build_object('companies',jsonb_build_array(jsonb_build_object(
  'company',pg_temp.g('company'),'resets',true,'instance','active')),'next',null),'paused last agent with no owners');
select is(pg_temp.host('obligations','{}',true),'{"companies":[],"next":null}'::jsonb,'other host sees nothing');
select throws_ok(format('select pg_temp.host(%L,''{}'',true)',op),'P0001','runtime_binding_invalid',op||' unrelated host')
  from unnest(array['retired_reset_poll','retired_reset_report','withdraw_ack']) op;
select throws_ok(format('select atum.host_company_brain(pg_temp.g(''host''),pg_temp.g(''inc''),encode(sha256(''d0-host-secret''::bytea),''hex''),null,%L,''{}'')',op),
  'P0001','runtime_invalid',op||' needs company')
  from unnest(array['site','ready','plan','index_commit','grant','check','record_retrieval','context_reset_poll',
    'context_reset_report','retired_reset_poll','retired_reset_report','withdraw_ack']) op;
select is(atum.company_brain_withdraw(pg_temp.g('company'),'testing')->>'state','withdrawing');
select throws_ok($$select atum.company_brain_withdraw(pg_temp.g('company'),'again')$$,'P0001','brain_not_ready');
select throws_ok($$select pg_temp.host('withdraw_ack','{"step":"inaccessible","evidence":{}}')$$,'P0001','brain_not_ready');
select throws_ok($$select pg_temp.host('withdraw_ack','{"step":"deletion_pending","evidence":{}}')$$,'P0001','brain_not_ready');
select is(pg_temp.host('withdraw_ack','{"step":"inaccessible","evidence":{"accessRemoved":true,"routeAbsent":true,
  "unitStopped":true,"clients":"database_dropped"}}'),'{"state":"inaccessible"}'::jsonb);
select throws_ok($$select pg_temp.host('withdraw_ack','{"step":"erased","evidence":{}}')$$,'P0001','brain_not_ready');
select is(pg_temp.host('withdraw_ack','{"step":"deletion_pending","evidence":{}}'),'{"state":"deletion_pending"}'::jsonb);
select is(pg_temp.host('withdraw_ack','{"step":"erased","evidence":{}}'),'{"state":"erased"}'::jsonb);
select ok(exists(select from atum_private.company_brain_retrievals) and exists(select from atum_private.company_brain_context_resets)
  and (select count(*)=2 from atum_private.company_brain_restrictions where finalized_at is null),'pending history survives erasure');
select is(pg_temp.host('obligations'),jsonb_build_object('companies',jsonb_build_array(jsonb_build_object(
  'company',pg_temp.g('company'),'resets',true,'instance',null)),'next',null),'discoverable after erasure');
select is(pg_temp.host('retired_reset_poll'),jsonb_build_object('resets',jsonb_build_array(
  jsonb_build_object('agent',pg_temp.g('agent'),'generation',1,'contextEpoch',2))),'home and latest epoch');
create function pg_temp.cleanup(epoch int, stamp timestamptz) returns jsonb language sql as $$
  select pg_temp.host('retired_reset_report',jsonb_build_object('agent',pg_temp.g('agent'),'generation',1,'contextEpoch',epoch,
    'evidence',jsonb_build_object('issued_at',clock_timestamp(),'runtime',jsonb_build_object('agent_id',pg_temp.g('agent'),
    'host_id',pg_temp.g('host'),'runtime_generation',1),'items',jsonb_build_array(
    jsonb_build_object('kind','container','state','exited','observed_at',stamp),
    jsonb_build_object('kind','conversation_stores','state','deleted','observed_at',stamp))))) $$;
select is(pg_temp.cleanup(1,clock_timestamp()),'{"cleared":false,"pending":true,"contextEpoch":2,"waiting":null}'::jsonb);
select throws_ok($$select pg_temp.cleanup(2,now()-interval '1 day')$$,'P0001','brain_reset_mismatch','stale evidence');
select is(pg_temp.cleanup(2,clock_timestamp()),'{"cleared":true,"pending":false,"contextEpoch":null,"waiting":null}'::jsonb);
select is(pg_temp.host('obligations'),'{"companies":[],"next":null}'::jsonb);
select ok(not exists(select from atum_private.company_brain_restrictions where finalized_at is null)
  and not exists(select from atum_private.company_brain_retrievals),'both restrictions drained');
select is(atum.company_brain_provision(pg_temp.g('company'),pg_temp.g('host'))->>'bindingGeneration','3','generation never reused');

with org as (insert into atum.principals(kind) select 'organization' from generate_series(1,65) returning id),
  workspace as (insert into atum_private.company_workspaces(principal,issuer,display_name,created_by,owner,onboarding_locale)
    select id,current_setting('d0.issuer'),'Test',pg_temp.g('owner'),pg_temp.g('owner'),'en' from org returning principal)
insert into atum_private.company_brain_instances(company,computer,edge_port)
  select principal,pg_temp.g('host'),33000+row_number() over () from workspace;
select throws_ok($$update atum_private.company_brain_instances set edge_port=33000 where edge_port=33001$$,
  '23505',null,'port is exclusive');
select is(jsonb_array_length(pg_temp.host('obligations')->'companies'),64,'obligations page cap');
select is(jsonb_array_length(pg_temp.host('obligations',jsonb_build_object('after',pg_temp.host('obligations')->'next'))->'companies'),
  2,'cursor resumes after last listed company');

select * from finish();
rollback;
