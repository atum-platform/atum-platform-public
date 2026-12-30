begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();

select ok((select bool_and(relrowsecurity) from pg_class where oid in (
  'atum_private.company_ai_identity_jobs'::regclass,
  'atum_private.company_ai_agents'::regclass,
  'atum_private.company_ai_leases'::regclass,
  'atum_private.company_ai_custody'::regclass,
  'atum_private.company_ai_session_operations'::regclass,
  'atum_private.company_ai_config_requests'::regclass,
  'atum_private.company_ai_channel_memberships'::regclass,
  'atum_private.company_ai_service_observations'::regclass
)), 'all 0321 identity, custody and membership state is RLS-fenced');
select ok(not has_table_privilege('service_role','atum_private.company_ai_agents','SELECT')
  and not has_table_privilege('authenticated','atum_private.company_ai_custody','SELECT'),
  'API roles have no ambient Company AI table access');
select is((select count(*)::text from unnest(array[
  'atum.company_ai_ensure(uuid)',
  'atum.company_ai_identity_bound(uuid,text,uuid,uuid,uuid,text,text,text)',
  'atum.company_ai_read(uuid,uuid)',
  'atum.company_ai_configure(uuid,uuid,jsonb)',
  'atum.company_ai_assignment_work(uuid,text,text)',
  'atum.company_ai_controller(uuid,text,uuid,text,jsonb)',
  'atum.company_ai_membership_work(uuid,text,text)',
  'atum.company_ai_channel_members(uuid,text,uuid,uuid)',
  'atum.company_ai_membership_reconciled(uuid,text,jsonb)'
]) f where has_function_privilege('service_role',f,'EXECUTE')),'9',
  'service role receives only the nine P3 entry points');
select ok(not has_function_privilege('service_role',
  'atum_private.company_ai_membership_plan(uuid,text,uuid,uuid)','EXECUTE'),
  'combined-plan helpers remain private');

select set_config('cai.issuer','https://company-ai-tap.invalid/'||gen_random_uuid(),true);
select set_config('cai.owner_subject','owner'||replace(gen_random_uuid()::text,'-',''),true);
select set_config('cai.successor_subject','successor'||replace(gen_random_uuid()::text,'-',''),true);
select set_config('cai.owner',atum.matrix_resolve_principal(
  current_setting('cai.issuer'),current_setting('cai.owner_subject'))->>'principal',true);
select set_config('cai.successor',atum.matrix_resolve_principal(
  current_setting('cai.issuer'),current_setting('cai.successor_subject'))->>'principal',true);
select set_config('cai.tmp',atum.matrix_human_user_record(current_setting('cai.owner')::uuid,
  current_setting('cai.issuer'),current_setting('cai.owner_subject'),'@cai-owner:matrix.invalid')::text,true);
select set_config('cai.tmp',atum.matrix_human_user_record(current_setting('cai.successor')::uuid,
  current_setting('cai.issuer'),current_setting('cai.successor_subject'),'@cai-successor:matrix.invalid')::text,true);
select set_config('cai.company',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('cai.company')::uuid,'organization');
insert into atum_private.company_workspaces(principal,issuer,display_name,created_by,owner)
  values(current_setting('cai.company')::uuid,current_setting('cai.issuer'),'Company AI TAP',
    current_setting('cai.owner')::uuid,current_setting('cai.owner')::uuid);
insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at,admission_epoch)
  values(current_setting('cai.company')::uuid,current_setting('cai.owner')::uuid,'admin','active',
    current_setting('cai.owner')::uuid,clock_timestamp(),1);

select is((select count(*)::text from atum_private.company_ai_identity_jobs
  where company=current_setting('cai.company')::uuid),'1',
  'company creation automatically reserves exactly one durable CoS identity');
select set_config('cai.ensure1',atum.company_ai_ensure(current_setting('cai.company')::uuid)::text,true);
select set_config('cai.ensure2',atum.company_ai_ensure(current_setting('cai.company')::uuid)::text,true);
select is(current_setting('cai.ensure1'),current_setting('cai.ensure2'),
  'duplicate ensure retries preserve the same agent and executor reservation');

select set_config('cai.controller',gen_random_uuid()::text,true);
insert into atum_private.cloud_controllers(id) values(current_setting('cai.controller')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
  values(current_setting('cai.controller')::uuid,repeat('c',64));
select set_config('cai.work',atum.company_ai_assignment_work(
  current_setting('cai.controller')::uuid,repeat('c',64),null)::text,true);
select is(jsonb_array_length(current_setting('cai.work')::jsonb->'_identityWork'),1,
  'the current controller receives one private resumable identity job');
select set_config('cai.agent',current_setting('cai.work')::jsonb#>>'{_identityWork,0,agentPrincipal}',true);
select set_config('cai.executor',current_setting('cai.work')::jsonb#>>'{_identityWork,0,executorId}',true);
select set_config('cai.bound',atum.company_ai_identity_bound(
  current_setting('cai.controller')::uuid,repeat('c',64),current_setting('cai.company')::uuid,
  current_setting('cai.agent')::uuid,current_setting('cai.executor')::uuid,current_setting('cai.issuer'),
  'COMPANYAIMAS','@chief-of-staff:matrix.invalid')::text,true);
select is(atum.company_ai_identity_bound_named(
  current_setting('cai.controller')::uuid,repeat('c',64),current_setting('cai.company')::uuid,
  current_setting('cai.agent')::uuid,current_setting('cai.executor')::uuid,current_setting('cai.issuer'),
  'COMPANYAIMAS','@chief-of-staff:matrix.invalid','Wendy')->'_handle'->>'handle','company_ai_tap_cos_bot',
  'company CoS provisioning uses its canonical company handle, not profile name');
set constraints all immediate;
savepoint retired_company_handle;
update atum_private.company_workspaces set retired_at=clock_timestamp() where principal=current_setting('cai.company')::uuid;
select is((select atum_private.alias_principal_live(p) from atum.principals p where id=current_setting('cai.company')::uuid),false,'retired organization is not usable despite active principal');
select is((select atum_private.alias_principal_live(p) from atum.principals p where id=current_setting('cai.agent')::uuid),false,'CoS bound to a retired company is not usable');
rollback to retired_company_handle;
select ok(atum.alias_of(current_setting('cai.agent')::uuid)->>'handle' like '%_bot','company CoS gets an alias without an assistant seat');
select is((atum.alias_directory_contacts(current_setting('cai.owner')::uuid,array['@chief-of-staff:matrix.invalid'])->'contacts'->0->>'linked')::boolean,true,'active company member can resolve company CoS handle');
select ok(atum.alias_directory_contacts(current_setting('cai.owner')::uuid,array['@chief-of-staff:matrix.invalid'])->'contacts'->0->>'handle' is not null,'company CoS contact carries alias');
set constraints all deferred;
select is(current_setting('cai.bound')::jsonb#>>'{binding,owner,kind}','company',
  'provider finish records the explicit organization-owner binding');
select is(current_setting('cai.bound')::jsonb#>>'{binding,capabilityProfile}','company_cited_answer',
  'the assignment has only the frozen company answer capability');
select is((select count(*)::text from atum.matrix_agents where owner=current_setting('cai.company')::uuid
  and principal=current_setting('cai.agent')::uuid),'1','CoS is registered in the canonical Matrix agent registry');
select is((select count(*)::text from atum.assistants where owner_principal=current_setting('cai.company')::uuid),'0',
  'the system CoS consumes no human personal-assistant seat');
select is((select kind from atum.matrix_executors where id=current_setting('cai.executor')::uuid),'company_ai',
  'the CoS executor uses the typed company provider branch');
select is((select kind from atum_private.cloud_enrollments where executor=current_setting('cai.executor')::uuid),'company_ai',
  'the one cloud enrollment is structurally disjoint from personal cloud enrollment');
select is((select location_kind from atum_private.agent_home_placements
  where agent_principal=current_setting('cai.agent')::uuid),'cloud',
  'the company CoS receives one authoritative cloud home by default');
select is((atum.company_ai_identity_bound(current_setting('cai.controller')::uuid,repeat('c',64),
  current_setting('cai.company')::uuid,current_setting('cai.agent')::uuid,current_setting('cai.executor')::uuid,
  current_setting('cai.issuer'),'COMPANYAIMAS','@chief-of-staff:matrix.invalid')#>>'{binding,agentPrincipal}'),
  current_setting('cai.agent'),'lost provider-finish response replays the same CoS identity');
select throws_ok(format('select atum.company_ai_identity_bound(%L,%L,%L,%L,%L,%L,%L,%L)',
  current_setting('cai.controller'),repeat('c',64),current_setting('cai.company'),current_setting('cai.agent'),
  current_setting('cai.executor'),current_setting('cai.issuer'),'DIFFERENTMAS','@different:matrix.invalid'),
  'PT409','matrix_request_conflict','a retry cannot redirect the company to a second identity');

select is(atum.company_ai_read(current_setting('cai.owner')::uuid,current_setting('cai.company')::uuid)
  #>>'{agent,displayName}','Trợ lý Company AI TAP','the Vietnamese default visible name preserves company casing');
select is(atum.company_ai_read(current_setting('cai.owner')::uuid,current_setting('cai.company')::uuid)
  ->>'canManage','true','the active company owner can manage the single off switch');

select set_config('cai.holder',gen_random_uuid()::text,true);
select set_config('cai.lease',atum.company_ai_controller(current_setting('cai.controller')::uuid,repeat('c',64),
  current_setting('cai.executor')::uuid,'lease',jsonb_build_object('schemaVersion',1,'operation','acquire',
    'assignmentEpoch',1,'homeEpoch',1,'holderId',current_setting('cai.holder')::uuid))::text,true);
select is(current_setting('cai.lease')::jsonb->>'state','held','the CoS acquires one fenced 90-second lease');
select set_config('cai.lease_token',current_setting('cai.lease')::jsonb->>'leaseToken',true);
select set_config('cai.session_begin',atum.company_ai_controller(current_setting('cai.controller')::uuid,repeat('c',64),
  current_setting('cai.executor')::uuid,'session_begin',jsonb_build_object('schemaVersion',1,'operation','create',
    'assignmentEpoch',1,'homeEpoch',1,'holderId',current_setting('cai.holder')::uuid,
    'leaseToken',current_setting('cai.lease_token'),'storeGeneration',1))::text,true);
select is(current_setting('cai.session_begin')::jsonb->>'providerAllowed','true',
  'exactly one provider session create is authorized');
select is(atum.company_ai_controller(current_setting('cai.controller')::uuid,repeat('c',64),
  current_setting('cai.executor')::uuid,'session_begin',jsonb_build_object('schemaVersion',1,'operation','create',
    'assignmentEpoch',1,'homeEpoch',1,'holderId',current_setting('cai.holder')::uuid,
    'leaseToken',current_setting('cai.lease_token'),'storeGeneration',1))->>'providerAllowed','false',
  'a crash retry cannot issue a second uncertain create');
select set_config('cai.session_expiry',(clock_timestamp()+interval '30 minutes')::text,true);
select is(atum.company_ai_controller(current_setting('cai.controller')::uuid,repeat('c',64),
  current_setting('cai.executor')::uuid,'session_commit',jsonb_build_object(
    'operationId',(current_setting('cai.session_begin')::jsonb->>'operationId')::uuid,
    'sessionId','COMPANYAISESSION','expiresAt',current_setting('cai.session_expiry'),
    'assignmentEpoch',1,'homeEpoch',1,'holderId',current_setting('cai.holder')::uuid,
    'leaseToken',current_setting('cai.lease_token'),'storeGeneration',1))->>'committed','true',
  'session commit requires the exact current assignment, home and lease');
select is(atum.company_ai_controller(current_setting('cai.controller')::uuid,repeat('c',64),
  current_setting('cai.executor')::uuid,'custody',jsonb_build_object('schemaVersion',1,'operation','put',
    'assignmentEpoch',1,'homeEpoch',1,'holderId',current_setting('cai.holder')::uuid,
    'leaseToken',current_setting('cai.lease_token'),'storeGeneration',1,'expectedGeneration',0,
    'sealedCiphertext','sealed-company-ai'))#>>'{custodyGeneration}','1',
  'CoS publishes its separate sealed custody once');
select is(atum.company_ai_read(current_setting('cai.owner')::uuid,current_setting('cai.company')::uuid)->>'state',
  'ready','active session plus exact custody makes the visible CoS ready');
select throws_ok(format('select atum.company_ai_controller(%L,%L,%L,%L,%L)',
  current_setting('cai.controller'),repeat('c',64),current_setting('cai.executor'),'custody',
  jsonb_build_object('schemaVersion',1,'operation','put','assignmentEpoch',1,'homeEpoch',1,
    'holderId',current_setting('cai.holder')::uuid,'leaseToken',current_setting('cai.lease_token'),
    'storeGeneration',1,'expectedGeneration',1,'sealedCiphertext','changed-company-ai')::text),
  'PT409','matrix_request_conflict','published CoS custody cannot be overwritten');

select set_config('cai.channel',gen_random_uuid()::text,true);
insert into atum_private.company_channels(id,company,display_name,state,created_by)
  values(current_setting('cai.channel')::uuid,current_setting('cai.company')::uuid,'Company AI','active',
    current_setting('cai.owner')::uuid);
insert into atum_private.company_channel_admissions(company,channel,member,membership_epoch,generation,state)
  values(current_setting('cai.company')::uuid,current_setting('cai.channel')::uuid,
    current_setting('cai.owner')::uuid,1,1,'active');
select set_config('cai.manager',atum.company_channel_manager_assign(current_setting('cai.controller')::uuid,
  repeat('c',64),current_setting('cai.issuer'),'COMPANYAIMANAGER','@company-ai-manager:matrix.invalid')::text,true);
select set_config('cai.manager_executor',current_setting('cai.manager')::jsonb->>'executorId',true);
update atum_private.company_channel_manager set session_state='active',session_id='COMPANYAIMANAGERSESSION',
  session_expires=clock_timestamp()+interval '30 minutes',trust='active',
  lease_holder=gen_random_uuid(),lease_token=repeat('m',64),lease_generation=1,
  lease_acquired=clock_timestamp(),lease_expires=clock_timestamp()+interval '90 seconds' where singleton;
update atum_private.company_channel_rooms room set create_attempted=true,room='!company-ai:matrix.invalid',
  room_digest=repeat('a',64),policy_witness=repeat('b',64),
  reconciled_authority_generation=w.generation,reconciled_channel_generation=ch.generation,
  reconciled_manager_epoch=1,reconciled_channel_state='active',
  reconciled_members=array[current_setting('cai.owner')::uuid],reconciled_exclusions='{}'
  from atum_private.company_workspaces w,atum_private.company_channels ch
  where room.company=current_setting('cai.company')::uuid and room.channel=current_setting('cai.channel')::uuid
    and w.principal=room.company and ch.company=room.company and ch.id=room.channel;

select set_config('cai.project',gen_random_uuid()::text,true);
insert into atum_private.company_projects(id,company,display_name,created_by)
  values(current_setting('cai.project')::uuid,current_setting('cai.company')::uuid,'Reader Project',current_setting('cai.owner')::uuid);
insert into atum_private.company_project_members(company,project,member)
  values(current_setting('cai.company')::uuid,current_setting('cai.project')::uuid,current_setting('cai.owner')::uuid);
update atum_private.company_channels set project=current_setting('cai.project')::uuid
  where company=current_setting('cai.company')::uuid and id=current_setting('cai.channel')::uuid;
insert into atum_private.company_project_source_sets(company,project,generation)
  values(current_setting('cai.company')::uuid,current_setting('cai.project')::uuid,1);
insert into atum_private.company_project_sources(company,project,kind,channel,state,enrolled_by,generation)
  values(current_setting('cai.company')::uuid,current_setting('cai.project')::uuid,'channel',
    current_setting('cai.channel')::uuid,'active',current_setting('cai.owner')::uuid,1);
select set_config('cai.reader',atum.company_project_reader_assign(current_setting('cai.controller')::uuid,
  repeat('c',64),current_setting('cai.company')::uuid,current_setting('cai.project')::uuid,
  current_setting('cai.issuer'),'COMPANYAIREADER','@company-ai-reader:matrix.invalid')::text,true);
select set_config('cai.reader_principal',current_setting('cai.reader')::jsonb->>'readerPrincipal',true);
select set_config('cai.reader_executor',current_setting('cai.reader')::jsonb->>'executorId',true);

select set_config('cai.membership_plan',atum.company_ai_channel_members(current_setting('cai.controller')::uuid,
  repeat('c',64),current_setting('cai.company')::uuid,current_setting('cai.channel')::uuid)::text,true);
select is(jsonb_array_length(current_setting('cai.membership_plan')::jsonb->'serviceUsers'),0,
  'current-members read starts from observed facts, never desired authority');
select set_config('cai.membership_work',atum.company_ai_membership_work(current_setting('cai.controller')::uuid,
  repeat('c',64),null)::text,true);
select is(jsonb_array_length(current_setting('cai.membership_work')::jsonb#>'{items,0,desiredServiceUsers}'),2,
  'one combined plan contains both the live reader and company CoS');
select is(current_setting('cai.membership_work')::jsonb#>>'{items,0,desiredServiceUsers,0,kind}',
  'project_reader','combined plan keeps the reader class explicit');
select is(current_setting('cai.membership_work')::jsonb#>>'{items,0,desiredServiceUsers,1,kind}',
  'company_cos','combined plan keeps the CoS class explicit');
select set_config('cai.scope_digest',current_setting('cai.membership_work')::jsonb#>>'{items,0,combinedScopeDigest}',true);
select set_config('cai.observed',jsonb_build_array(
  jsonb_build_object('kind','project_reader','principal',current_setting('cai.reader_principal'),
    'userId','@company-ai-reader:matrix.invalid','membership','join','joinEventId','$reader:matrix.invalid'),
  jsonb_build_object('kind','company_cos','principal',current_setting('cai.agent'),
    'userId','@chief-of-staff:matrix.invalid','membership','join','joinEventId','$cos:matrix.invalid'))::text,true);
select is(atum.company_ai_membership_reconciled(current_setting('cai.controller')::uuid,repeat('c',64),
  jsonb_build_object('schemaVersion',1,'operation','reconciled','companyId',current_setting('cai.company'),
    'channelId',current_setting('cai.channel'),'roomId','!company-ai:matrix.invalid','managerAssignmentEpoch',1,
    'combinedScopeDigest',current_setting('cai.scope_digest'),'policyWitness',repeat('f',64),
    'observedServiceUsers',jsonb_build_array(
      jsonb_build_object('kind','project_reader','principal',current_setting('cai.reader_principal'),
        'userId','@company-ai-reader:matrix.invalid','membership','join','joinEventId','$reader:matrix.invalid'),
      jsonb_build_object('kind','company_cos','principal',current_setting('cai.agent'),
        'userId','@chief-of-staff:matrix.invalid','membership','ban','joinEventId',null))))->>'_error',
  'update_required','a manager can never acknowledge banning the live CoS');
select is(atum.company_ai_membership_reconciled(current_setting('cai.controller')::uuid,repeat('c',64),
  jsonb_build_object('schemaVersion',1,'operation','reconciled','companyId',current_setting('cai.company'),
    'channelId',current_setting('cai.channel'),'roomId','!company-ai:matrix.invalid','managerAssignmentEpoch',1,
    'combinedScopeDigest',current_setting('cai.scope_digest'),'policyWitness',repeat('f',64),
    'observedServiceUsers',current_setting('cai.observed')::jsonb))->>'recorded','true',
  'the exact observed reader plus CoS roster records once');
select is(atum_private.company_ai_membership_plan(current_setting('cai.controller')::uuid,repeat('c',64),
  current_setting('cai.company')::uuid,current_setting('cai.channel')::uuid)->>'needsReconcile','false',
  'exact combined observation satisfies the whole service roster');
select is(jsonb_array_length(atum.company_ai_channel_members(current_setting('cai.controller')::uuid,repeat('c',64),
  current_setting('cai.company')::uuid,current_setting('cai.channel')::uuid)->'serviceUsers'),2,
  'current-members returns both observed service classes');

insert into atum_private.company_channel_manager_custody(assignment_epoch,generation,sealed)
  values(1,1,repeat('M',64));
insert into atum_private.company_project_reader_custody(reader,assignment_epoch,generation,sealed)
  values(current_setting('cai.reader_executor')::uuid,1,1,repeat('R',64));
select is((select count(*)::text from atum_private.company_ai_custody),'1',
  'CoS custody has exactly its own record');
select ok((select sealed from atum_private.company_channel_manager_custody where assignment_epoch=1)
    is distinct from (select sealed_ciphertext from atum_private.company_ai_custody limit 1)
  and (select sealed from atum_private.company_project_reader_custody
      where reader=current_setting('cai.reader_executor')::uuid)
    is distinct from (select sealed_ciphertext from atum_private.company_ai_custody limit 1),
  'manager, project reader and CoS keep separate custody material');

select set_config('cai.off_request',gen_random_uuid()::text,true);
select is(atum.company_ai_configure(current_setting('cai.owner')::uuid,current_setting('cai.company')::uuid,
  jsonb_build_object('schemaVersion',1,'requestId',current_setting('cai.off_request')::uuid,
    'expectedRevision',1,'enabled',false))->>'state','paused','one owner switch pauses Company AI');
select is(atum_private.company_ai_membership_plan(current_setting('cai.controller')::uuid,repeat('c',64),
  current_setting('cai.company')::uuid,current_setting('cai.channel')::uuid)
  #>>'{excludedServiceUsers,0,kind}','company_cos','off moves the CoS out of the live service roster');
select set_config('cai.on_request',gen_random_uuid()::text,true);
select is(atum.company_ai_configure(current_setting('cai.owner')::uuid,current_setting('cai.company')::uuid,
  jsonb_build_object('schemaVersion',1,'requestId',current_setting('cai.on_request')::uuid,
    'expectedRevision',2,'enabled',true))#>>'{agent,principal}',current_setting('cai.agent'),
  'turning Company AI back on preserves the same CoS identity');

insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at,admission_epoch)
  values(current_setting('cai.company')::uuid,current_setting('cai.successor')::uuid,'admin','active',
    current_setting('cai.owner')::uuid,clock_timestamp(),1);
update atum_private.company_workspaces set owner=current_setting('cai.successor')::uuid
  where principal=current_setting('cai.company')::uuid;
update atum_private.company_memberships set state='removed',accepted_at=null
  where company=current_setting('cai.company')::uuid and member=current_setting('cai.owner')::uuid;
select is(atum.company_ai_read(current_setting('cai.successor')::uuid,current_setting('cai.company')::uuid)
  #>>'{agent,principal}',current_setting('cai.agent'),
  'owner departure and transfer preserve the one visible company CoS');
select is(atum.company_ai_read(current_setting('cai.successor')::uuid,current_setting('cai.company')::uuid)
  ->>'canManage','true','the successor owner receives the same off switch without setup');

select * from finish();
rollback;
