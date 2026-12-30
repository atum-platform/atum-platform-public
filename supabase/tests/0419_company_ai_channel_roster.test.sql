begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\set roster_checkpoint true
\ir fixtures/0412_company_ai_controller_auth.seed.sql
-- A real active company teammate admitted only to a private sibling must be absent.
select set_config('c419.subject','private'||replace(gen_random_uuid()::text,'-',''),true);
select set_config('c419.outsider',atum.matrix_resolve_principal(current_setting('c323.issuer'),current_setting('c419.subject'))->>'principal',true);
select atum.matrix_human_user_record(current_setting('c419.outsider')::uuid,current_setting('c323.issuer'),
  current_setting('c419.subject'),'@private-outsider:'||current_setting('c412.domain'));
insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at,admission_epoch)
values(current_setting('c323.company')::uuid,current_setting('c419.outsider')::uuid,'member','active',
  current_setting('c323.owner')::uuid,clock_timestamp(),1);
select set_config('c419.private',gen_random_uuid()::text,true);
insert into atum_private.company_channels(id,company,display_name,state,visibility,created_by)
values(current_setting('c419.private')::uuid,current_setting('c323.company')::uuid,'Private sibling','active','private',current_setting('c323.owner')::uuid);
insert into atum_private.company_channel_admission_counters(company,channel,member,generation)
values(current_setting('c323.company')::uuid,current_setting('c419.private')::uuid,current_setting('c419.outsider')::uuid,1);
insert into atum_private.company_channel_admissions(company,channel,member,membership_epoch,generation,state)
values(current_setting('c323.company')::uuid,current_setting('c419.private')::uuid,current_setting('c419.outsider')::uuid,1,1,'active');
select set_config('c419.roster',atum.company_ai_channel_roster_v1(
  current_setting('c323.controller')::uuid,current_setting('c412.digest'),current_setting('c323.executor')::uuid,
  jsonb_build_object('schemaVersion',1,'taskId',current_setting('c323.task1')::uuid,
  'leaseToken',current_setting('c323.lease_token')))::text,true);
select is(current_setting('c419.roster')::jsonb->>'channelId',current_setting('c323.channel'),'roster derives channel from live task');
select is(current_setting('c419.roster')::jsonb->>'companyId',current_setting('c323.company'),'roster derives company from live task');
select ok(jsonb_array_length(current_setting('c419.roster')::jsonb->'members')=2,'roster contains exactly one admitted human and the CoS');
select ok(not has_function_privilege('authenticated','atum.company_ai_channel_roster_v1(uuid,text,uuid,jsonb)','execute'),'authenticated cannot bypass controller authority');
select throws_ok($q$select atum.company_ai_channel_roster_v1(current_setting('c323.controller')::uuid,
  repeat('9',64),current_setting('c323.executor')::uuid,jsonb_build_object('schemaVersion',1,
  'taskId',current_setting('c323.task1')::uuid,'leaseToken',current_setting('c323.lease_token')))$q$,
  'P0001','matrix_denied','invalid controller credential cannot read membership');
select ok(current_setting('c419.roster') not like '%private-outsider%','private sibling member never appears');
select ok(exists(select 1 from jsonb_array_elements(current_setting('c419.roster')::jsonb->'members') m
  where m->>'kind'='human' and m->>'role'='owner'),'company owner role is preserved');
-- Reuse the real dispatched task for every denial; no caller-provided channel selector.
create function pg_temp.roster() returns jsonb language sql as $$
  select atum.company_ai_channel_roster_v1(current_setting('c323.controller')::uuid,
    current_setting('c412.digest'),current_setting('c323.executor')::uuid,
    jsonb_build_object('schemaVersion',1,'taskId',current_setting('c323.task1')::uuid,
    'leaseToken',current_setting('c323.lease_token')))
$$;
select ok(exists(select 1 from jsonb_array_elements(pg_temp.roster()->'members') m
  where m->>'kind'='assistant' and m->>'role'='company_cos'),'CoS is labelled as an assistant');
insert into atum_private.company_project_reader_memberships(reader,company,project,source,channel,desired)
values(current_setting('c323.reader')::uuid,current_setting('c323.company')::uuid,
  current_setting('c323.project')::uuid,current_setting('c323.source')::uuid,current_setting('c323.channel')::uuid,true)
on conflict(reader,source) do update set desired=true;
insert into atum_private.company_ai_service_observations(company,channel,principal,kind,user_id,membership,
  join_event,manager_assignment_epoch,combined_scope_digest,room,policy_witness)
values(current_setting('c323.company')::uuid,current_setting('c323.channel')::uuid,current_setting('c323.reader_principal')::uuid,
  'project_reader','@c323-reader:'||current_setting('c412.domain'),'join','$reader',1,repeat('c',64),
  '!c323:'||current_setting('c412.domain'),repeat('d',64));
select ok(exists(select 1 from jsonb_array_elements(pg_temp.roster()->'members') m
  where m->>'kind'='assistant' and m->>'role'='project_reader'),'project reader is labelled as an assistant');
select ok(pg_temp.roster()::text not like '%suspended-human%','suspended human is excluded despite active admission');
select is((select visibility from atum_private.company_channels where id=current_setting('c323.channel')::uuid),'private','turn fixture really is a private channel');
select ok(exists(select 1 from jsonb_array_elements(pg_temp.roster()->'members') m
  where m->>'kind'='human' and m->>'role'='owner'),'private turn channel includes its admitted owner');
select ok(exists(select 1 from jsonb_array_elements(pg_temp.roster()->'members') m
  where m->>'handle'=current_setting('c419.handle')),'public human handle is exposed');
savepoint expired_lease;
update atum_private.company_ai_leases set acquired_at=clock_timestamp()-interval '2 minutes',expires_at=clock_timestamp()-interval '1 second'
  where executor=current_setting('c323.executor')::uuid;
select throws_ok('select pg_temp.roster()','P0001','matrix_denied','expired lease cannot read roster');
rollback to expired_lease;
select set_config('c412.other',gen_random_uuid()::text,true);
select set_config('c412.other_digest',repeat('4',64),true);
insert into atum_private.cloud_controllers(id) values(current_setting('c412.other')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
values(current_setting('c412.other')::uuid,current_setting('c412.other_digest'));
select set_config('c412.company',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('c412.company')::uuid,'organization');
insert into atum_private.company_workspaces(principal,issuer,display_name,created_by,owner)
values(current_setting('c412.company')::uuid,current_setting('c323.issuer'),'Other company',
  current_setting('c323.owner')::uuid,current_setting('c323.owner')::uuid);
insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at,admission_epoch)
values(current_setting('c412.company')::uuid,current_setting('c323.owner')::uuid,'admin','active',
  current_setting('c323.owner')::uuid,clock_timestamp(),1);
select set_config('c412.work',atum.company_ai_assignment_work(current_setting('c412.other')::uuid,current_setting('c412.other_digest'),null)::text,true);
select atum.company_ai_identity_bound(current_setting('c412.other')::uuid,current_setting('c412.other_digest'),
  current_setting('c412.company')::uuid,(current_setting('c412.work')::jsonb#>>'{_identityWork,0,agentPrincipal}')::uuid,
  (current_setting('c412.work')::jsonb#>>'{_identityWork,0,executorId}')::uuid,
  current_setting('c323.issuer'),'C412OTHER',('@c412-other:'||current_setting('c412.domain')));
update atum_private.cloud_enrollments set state='active',trust='trusted' where controller=current_setting('c412.other')::uuid;
select ok(exists(select 1 from atum_private.cloud_enrollments ce
  join atum_private.company_ai_agents ai on ai.executor=ce.executor
  where ce.controller=current_setting('c412.other')::uuid and ai.company=current_setting('c412.company')::uuid
    and ce.executor<>current_setting('c323.executor')::uuid),'other controller really has another company enrollment');
select throws_ok($q$select atum.company_ai_channel_roster_v1(current_setting('c412.other')::uuid,
  current_setting('c412.other_digest'),current_setting('c323.executor')::uuid,
  jsonb_build_object('schemaVersion',1,'taskId',current_setting('c323.task1')::uuid,
  'leaseToken',current_setting('c323.lease_token')))$q$,'P0001','matrix_denied','other controller cannot read this company executor roster');
select throws_ok($q$select atum.company_ai_channel_roster_v1(current_setting('c323.controller')::uuid,
  current_setting('c412.digest'),(current_setting('c412.work')::jsonb#>>'{_identityWork,0,executorId}')::uuid,
  jsonb_build_object('schemaVersion',1,'taskId',current_setting('c323.task1')::uuid,
  'leaseToken',current_setting('c323.lease_token')))$q$,'P0001','matrix_denied','other company executor cannot read this run roster');
select * from finish();
rollback;
