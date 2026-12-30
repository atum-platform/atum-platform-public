begin;
create extension if not exists pgtap with schema extensions;
select plan(36);

select ok((select bool_and(relrowsecurity) from pg_class where oid in (
  'atum_private.company_project_brief_sets'::regclass,
  'atum_private.company_project_brief_versions'::regclass,
  'atum_private.company_project_brief_items'::regclass,
  'atum_private.company_project_brief_corrections'::regclass,
  'atum_private.company_project_brief_requests'::regclass)),
  'brief versions, items, corrections and requests are private RLS state');
select is((select count(*)::text from unnest(array[
  'atum.company_project_brief_commit(uuid,text,uuid,jsonb)',
  'atum.company_project_brief_read(uuid,uuid,uuid)',
  'atum.company_project_brief_correct(uuid,uuid,uuid,jsonb)'
]) f where has_function_privilege('service_role',f,'EXECUTE')),'3',
  'service role receives only the three brief entry points');
select ok(not has_function_privilege('authenticated',
    'atum.company_project_brief_read(uuid,uuid,uuid)','EXECUTE')
  and not has_function_privilege('service_role',
    'atum_private.company_project_brief_commit(uuid,text,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('service_role',
    'atum_private.company_project_brief_generation_valid(jsonb)','EXECUTE')
  and not has_table_privilege('service_role','atum_private.company_project_brief_items','SELECT'),
  'ambient roles cannot execute or read project brief authority');
select is((select count(*)::text from information_schema.columns
  where table_schema='atum_private' and table_name like 'company_project_brief%'
    and column_name in ('message_body','file_bytes','access_token','lease_token')),'0',
  'brief persistence contains no raw message, file or credential column');

select set_config('tpb.issuer','https://project-brief-tap.invalid/'||gen_random_uuid(),true);
select set_config('tpb.owner_subject','owner'||replace(gen_random_uuid()::text,'-',''),true);
select set_config('tpb.member_subject','member'||replace(gen_random_uuid()::text,'-',''),true);
select set_config('tpb.outsider_subject','outsider'||replace(gen_random_uuid()::text,'-',''),true);
select set_config('tpb.owner',atum.matrix_resolve_principal(current_setting('tpb.issuer'),current_setting('tpb.owner_subject'))->>'principal',true);
select set_config('tpb.member',atum.matrix_resolve_principal(current_setting('tpb.issuer'),current_setting('tpb.member_subject'))->>'principal',true);
select set_config('tpb.outsider',atum.matrix_resolve_principal(current_setting('tpb.issuer'),current_setting('tpb.outsider_subject'))->>'principal',true);
select set_config('tpb.company',(atum.company_workspace_command(current_setting('tpb.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Project Brief TAP'))#>>'{company,id}'),true);
select set_config('tpb.tmp',atum.company_workspace_command(current_setting('tpb.owner')::uuid,'invite',
  current_setting('tpb.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'memberPrincipal',current_setting('tpb.member'),'role','member'))::text,true);
select set_config('tpb.invitation',atum.company_workspace_command(current_setting('tpb.member')::uuid,'list',null,'{}')
  #>>'{invitations,0,id}',true);
select set_config('tpb.tmp',atum.company_workspace_command(current_setting('tpb.member')::uuid,'accept',
  current_setting('tpb.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'invitationId',current_setting('tpb.invitation')))::text,true);
select set_config('tpb.project',atum.company_workspace_command(current_setting('tpb.owner')::uuid,'create-project',
  current_setting('tpb.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),'displayName','Launch'))
  #>>'{projects,0,id}',true);
select set_config('tpb.tmp',atum.company_workspace_command(current_setting('tpb.owner')::uuid,'project-member',
  current_setting('tpb.company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'projectId',current_setting('tpb.project'),'memberPrincipal',current_setting('tpb.member'),'included',true))::text,true);
select set_config('tpb.channel',atum.company_channel_command(current_setting('tpb.owner')::uuid,'create',
  current_setting('tpb.company')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),
  'displayName','Launch','projectId',current_setting('tpb.project')))#>>'{channel,id}',true);

select set_config('tpb.controller',gen_random_uuid()::text,true);
insert into atum_private.cloud_controllers(id) values(current_setting('tpb.controller')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
  values(current_setting('tpb.controller')::uuid,repeat('c',64));
select set_config('tpb.manager',atum.company_channel_manager_assign(current_setting('tpb.controller')::uuid,
  repeat('c',64),current_setting('tpb.issuer'),'PROJECTBRIEFMANAGER',
  '@project-brief-manager:matrix.invalid')::text,true);
select set_config('tpb.manager_executor',current_setting('tpb.manager')::jsonb->>'executorId',true);
select set_config('tpb.manager_holder',gen_random_uuid()::text,true);
select set_config('tpb.manager_lease',atum.company_channel_manager_controller(
  current_setting('tpb.controller')::uuid,repeat('c',64),current_setting('tpb.manager_executor')::uuid,
  jsonb_build_object('operation','lease-acquire','holderId',current_setting('tpb.manager_holder')::uuid,
    'assignmentEpoch',1))::text,true);
select set_config('tpb.manager_token',current_setting('tpb.manager_lease')::jsonb->>'leaseToken',true);

update atum_private.company_channels set state='active'
  where company=current_setting('tpb.company')::uuid and id=current_setting('tpb.channel')::uuid;
update atum_private.company_channel_rooms room set create_attempted=true,
  room='!project-brief:matrix.invalid',room_digest=repeat('a',64),policy_witness=repeat('b',64),
  reconciled_authority_generation=w.generation,reconciled_channel_generation=ch.generation,
  reconciled_manager_epoch=1,reconciled_channel_state='active',
  reconciled_members=(select array_agg(m.member order by m.member)
    from atum_private.company_memberships m where m.company=room.company and m.state='active'),
  reconciled_exclusions='{}'
  from atum_private.company_workspaces w,atum_private.company_channels ch
  where room.company=current_setting('tpb.company')::uuid and room.channel=current_setting('tpb.channel')::uuid
    and w.principal=room.company and ch.company=room.company and ch.id=room.channel;

select set_config('tpb.tmp',atum.company_project_sources_command(current_setting('tpb.owner')::uuid,
  current_setting('tpb.company')::uuid,current_setting('tpb.project')::uuid,
  jsonb_build_object('requestId',gen_random_uuid(),'operation','include_channel',
    'channelId',current_setting('tpb.channel')::uuid,'expectedSourceGeneration',0))::text,true);
select set_config('tpb.source',(select id::text from atum_private.company_project_sources
  where company=current_setting('tpb.company')::uuid and project=current_setting('tpb.project')::uuid
    and kind='channel' and state='active'),true);
select set_config('tpb.assignment',atum.company_project_reader_assign(current_setting('tpb.controller')::uuid,
  repeat('c',64),current_setting('tpb.company')::uuid,current_setting('tpb.project')::uuid,
  current_setting('tpb.issuer'),'PROJECTBRIEFREADER','@project-brief-reader:matrix.invalid')::text,true);
select set_config('tpb.reader',current_setting('tpb.assignment')::jsonb->>'executorId',true);
select set_config('tpb.reader_principal',current_setting('tpb.assignment')::jsonb->>'readerPrincipal',true);
select set_config('tpb.holder',gen_random_uuid()::text,true);
select set_config('tpb.lease',atum.company_project_reader_controller(current_setting('tpb.controller')::uuid,
  repeat('c',64),current_setting('tpb.reader')::uuid,jsonb_build_object('operation','lease-acquire',
  'holderId',current_setting('tpb.holder')::uuid,'assignmentEpoch',1))::text,true);
select set_config('tpb.token',current_setting('tpb.lease')::jsonb->>'leaseToken',true);
select set_config('tpb.session_begin',atum.company_project_reader_controller(current_setting('tpb.controller')::uuid,
  repeat('c',64),current_setting('tpb.reader')::uuid,jsonb_build_object('operation','session-begin','action','create',
  'holderId',current_setting('tpb.holder')::uuid,'leaseToken',current_setting('tpb.token'),
  'assignmentEpoch',1,'storeGeneration',1))::text,true);
select set_config('tpb.session_operation',current_setting('tpb.session_begin')::jsonb->>'sessionOperationId',true);
select set_config('tpb.session_expires',(clock_timestamp()+interval '30 minutes')::text,true);
select set_config('tpb.tmp',atum.company_project_reader_controller(current_setting('tpb.controller')::uuid,
  repeat('c',64),current_setting('tpb.reader')::uuid,jsonb_build_object('operation','session-commit',
  'operationId',current_setting('tpb.session_operation'),'sessionId','PROJECTBRIEFSESSION',
  'expiresAt',current_setting('tpb.session_expires'),'holderId',current_setting('tpb.holder')::uuid,
  'leaseToken',current_setting('tpb.token'),'assignmentEpoch',1,'storeGeneration',1))::text,true);
select set_config('tpb.tmp',atum.company_project_reader_controller(current_setting('tpb.controller')::uuid,
  repeat('c',64),current_setting('tpb.reader')::uuid,jsonb_build_object('operation','custody-put',
  'holderId',current_setting('tpb.holder')::uuid,'leaseToken',current_setting('tpb.token'),
  'assignmentEpoch',1,'storeGeneration',1,'expectedGeneration',0,'sealed',repeat('S',64)))::text,true);
select set_config('tpb.membership',atum.company_project_reader_channel_members(
  current_setting('tpb.controller')::uuid,repeat('c',64),current_setting('tpb.company')::uuid,
  current_setting('tpb.channel')::uuid)::text,true);
select set_config('tpb.tmp',atum.company_project_reader_membership_reconciled(
  current_setting('tpb.controller')::uuid,repeat('c',64),jsonb_build_object('schemaVersion',2,'operation','reconciled',
  'companyId',current_setting('tpb.company'),'channelId',current_setting('tpb.channel'),
  'roomId','!project-brief:matrix.invalid','companyGeneration',(current_setting('tpb.membership')::jsonb->>'companyGeneration')::bigint,
  'channelGeneration',(current_setting('tpb.membership')::jsonb->>'channelGeneration')::bigint,
  'managerAssignmentEpoch',1,'holderId',current_setting('tpb.manager_holder')::uuid,
  'leaseToken',current_setting('tpb.manager_token'),'desiredReaderPrincipals',
  jsonb_build_array(current_setting('tpb.reader_principal')),'excludedReaderPrincipals','[]'::jsonb,
  'policyWitness',repeat('f',64)))::text,true);
select set_config('tpb.observed',clock_timestamp()::text,true);
select set_config('tpb.receipt',jsonb_build_object('schemaVersion',2,'operation','commit',
  'companyId',current_setting('tpb.company'),'projectId',current_setting('tpb.project'),
  'sourceId',current_setting('tpb.source'),'kind','channel',
  'authorityGeneration',(select generation from atum_private.company_workspaces where principal=current_setting('tpb.company')::uuid),
  'sourceGeneration',1,'assignmentEpoch',1,'holderId',current_setting('tpb.holder')::uuid,
  'leaseToken',current_setting('tpb.token'),'state','live','observedAt',current_setting('tpb.observed'),
  'roomId','!project-brief:matrix.invalid','throughEventId','$event:matrix.invalid',
  'policyWitness',repeat('f',64))::text,true);
select set_config('tpb.tmp',atum.company_project_reader_receipt_commit(current_setting('tpb.controller')::uuid,
  repeat('c',64),current_setting('tpb.reader')::uuid,current_setting('tpb.receipt')::jsonb)::text,true);

select throws_ok(format('select atum.company_project_brief_read(%L,%L,%L)',
  current_setting('tpb.outsider'),current_setting('tpb.company'),current_setting('tpb.project')),
  'P0001','matrix_denied','outsider learns no brief metadata');
select is(atum.company_project_brief_read(current_setting('tpb.owner')::uuid,
  current_setting('tpb.company')::uuid,current_setting('tpb.project')::uuid)->>'coverage',
  'pending','live source receipts do not fabricate a brief');
select ok(not (atum.company_project_brief_read(current_setting('tpb.owner')::uuid,
  current_setting('tpb.company')::uuid,current_setting('tpb.project')::uuid) ? 'sections'),
  'pending brief contains no stale or fabricated sections');

select set_config('tpb.commit',jsonb_build_object('schemaVersion',3,'operation','commit_brief',
  'companyId',current_setting('tpb.company'),'projectId',current_setting('tpb.project'),
  'authorityGeneration',(select generation from atum_private.company_workspaces where principal=current_setting('tpb.company')::uuid),
  'sourceGeneration',1,'assignmentEpoch',1,'holderId',current_setting('tpb.holder')::uuid,
  'leaseToken',current_setting('tpb.token'),'observations',jsonb_build_array(jsonb_build_object(
    'kind','channel','sourceId',current_setting('tpb.source'),'roomId','!project-brief:matrix.invalid',
    'throughEventId','$event:matrix.invalid','policyWitness',repeat('f',64),
    'observedAt',current_setting('tpb.observed'))),'items',jsonb_build_array(jsonb_build_object(
    'itemId',repeat('a',64),'section','decision','excerpt','Ship Friday at 17:00 ICT.',
    'citation',jsonb_build_object('kind','channel','sourceId',current_setting('tpb.source'),
      'channelId',current_setting('tpb.channel'),'eventId','$decision:matrix.invalid',
      'at',current_setting('tpb.observed')))),'gaps','[]'::jsonb,
  'observedAt',current_setting('tpb.observed'))::text,true);
select throws_ok(format('select atum.company_project_brief_commit(%L,%L,%L,%L)',
  current_setting('tpb.controller'),repeat('c',64),current_setting('tpb.reader'),
  (current_setting('tpb.commit')::jsonb||jsonb_build_object('accessToken','forbidden'))::text),
  'P0001','matrix_invalid','controller cannot add a credential or undeclared field to a brief');
select throws_ok(format('select atum.company_project_brief_commit(%L,%L,%L,%L)',
  current_setting('tpb.controller'),repeat('c',64),current_setting('tpb.reader'),
  jsonb_set(current_setting('tpb.commit')::jsonb,'{authorityGeneration}','1.5'::jsonb)::text),
  'P0001','matrix_invalid','fractional controller generations fail as invalid before any cast');
select is(atum.company_project_brief_commit(current_setting('tpb.controller')::uuid,repeat('c',64),
  current_setting('tpb.reader')::uuid,current_setting('tpb.commit')::jsonb)->>'accepted','true',
  'held current reader commits one deterministic brief');
select is((select current_version::text from atum_private.company_project_brief_sets
  where company=current_setting('tpb.company')::uuid and project=current_setting('tpb.project')::uuid),'1',
  'first base brief is version one');
select is(atum.company_project_brief_read(current_setting('tpb.owner')::uuid,
  current_setting('tpb.company')::uuid,current_setting('tpb.project')::uuid)->>'coverage','live',
  'current exact brief is live');
select is(atum.company_project_brief_read(current_setting('tpb.owner')::uuid,
  current_setting('tpb.company')::uuid,current_setting('tpb.project')::uuid)
  #>>'{sections,decisions,0,excerpt}','Ship Friday at 17:00 ICT.',
  'live brief exposes only the bounded deterministic excerpt');
select ok(atum.company_project_brief_read(current_setting('tpb.owner')::uuid,
  current_setting('tpb.company')::uuid,current_setting('tpb.project')::uuid)::text not like '%roomId%'
  and atum.company_project_brief_read(current_setting('tpb.owner')::uuid,
  current_setting('tpb.company')::uuid,current_setting('tpb.project')::uuid)::text not like '%policyWitness%',
  'native brief exposes neither room nor reader policy witness');
select is(atum.company_project_brief_commit(current_setting('tpb.controller')::uuid,repeat('c',64),
  current_setting('tpb.reader')::uuid,current_setting('tpb.commit')::jsonb)->>'briefVersion','1',
  'lost brief response replays the same base version');
select throws_ok(format('select atum.company_project_brief_commit(%L,%L,%L,%L)',
  current_setting('tpb.controller'),repeat('c',64),current_setting('tpb.reader'),
  jsonb_set(current_setting('tpb.commit')::jsonb,'{items,0,excerpt}','"changed"')::text),
  'PT409','matrix_request_conflict','same observation cannot rewrite deterministic brief meaning');
select throws_ok(format('select atum.company_project_brief_commit(%L,%L,%L,%L)',
  current_setting('tpb.controller'),repeat('c',64),current_setting('tpb.reader'),
  jsonb_set(current_setting('tpb.commit')::jsonb,'{gaps}',
    '[{"code":"receipt_pending"},{"code":"receipt_pending"}]'::jsonb)::text),
  'P0001','matrix_invalid','brief gaps are a bounded unique set');
select throws_ok(format('select atum.company_project_brief_commit(%L,%L,%L,%L)',
  current_setting('tpb.controller'),repeat('c',64),current_setting('tpb.reader'),
  jsonb_set(current_setting('tpb.commit')::jsonb,'{items}',(
    select jsonb_agg(jsonb_build_object('itemId',lpad(to_hex(n),64,'0'),'section','decision',
      'excerpt','bounded','citation',jsonb_build_object('kind','channel',
        'sourceId',current_setting('tpb.source'),'channelId',current_setting('tpb.channel'),
        'eventId','$decision-'||n||':matrix.invalid','at',current_setting('tpb.observed'))) order by n)
    from generate_series(1,11) n))::text),
  'P0001','matrix_invalid','per-section caps preserve the frozen brief envelope');
select throws_ok(format('select atum.company_project_brief_commit(%L,%L,%L,%L)',
  current_setting('tpb.controller'),repeat('c',64),current_setting('tpb.reader'),
  jsonb_set(current_setting('tpb.commit')::jsonb,'{items,0,citation,at}',
    to_jsonb((current_setting('tpb.observed')::timestamptz+interval '1 second')::text))::text),
  'P0001','matrix_denied','a citation cannot claim evidence after its exact source observation');

select set_config('tpb.correction_request',gen_random_uuid()::text,true);
select set_config('tpb.correction',jsonb_build_object('requestId',current_setting('tpb.correction_request')::uuid,
  'expectedBriefVersion',1,'expectedSourceGeneration',1,'targetItemId',repeat('a',64),
  'text','Friday means 17:00 ICT.')::text,true);
select throws_ok(format('select atum.company_project_brief_correct(%L,%L,%L,%L)',
  current_setting('tpb.owner'),current_setting('tpb.company'),current_setting('tpb.project'),
  jsonb_set(current_setting('tpb.correction')::jsonb,'{expectedBriefVersion}','1.5'::jsonb)::text),
  'P0001','matrix_invalid','fractional correction generations fail as invalid before any cast');
select is(atum.company_project_brief_correct(current_setting('tpb.owner')::uuid,
  current_setting('tpb.company')::uuid,current_setting('tpb.project')::uuid,
  current_setting('tpb.correction')::jsonb)->>'briefVersion','2',
  'project member correction creates one new derived version');
select is(atum.company_project_brief_read(current_setting('tpb.owner')::uuid,
  current_setting('tpb.company')::uuid,current_setting('tpb.project')::uuid)
  #>>'{corrections,0,text}','Friday means 17:00 ICT.','correction text is append-only evidence');
select is(atum.company_project_brief_read(current_setting('tpb.owner')::uuid,
  current_setting('tpb.company')::uuid,current_setting('tpb.project')::uuid)
  #>>'{corrections,0,authoredByMe}','true','correction author sees exact attribution without identity leakage');
select is(atum.company_project_brief_read(current_setting('tpb.member')::uuid,
  current_setting('tpb.company')::uuid,current_setting('tpb.project')::uuid)
  #>>'{corrections,0,authoredByMe}','false','another project member sees shared correction without actor identity');
select is(atum.company_project_brief_correct(current_setting('tpb.owner')::uuid,
  current_setting('tpb.company')::uuid,current_setting('tpb.project')::uuid,
  current_setting('tpb.correction')::jsonb)->>'briefVersion','2','correction replay creates no second version');
select is((select count(*)::text from atum_private.company_project_brief_corrections
  where company=current_setting('tpb.company')::uuid and project=current_setting('tpb.project')::uuid),'1',
  'correction replay stores one append-only row');
select throws_ok(format('select atum.company_project_brief_correct(%L,%L,%L,%L)',
  current_setting('tpb.owner'),current_setting('tpb.company'),current_setting('tpb.project'),
  jsonb_set(current_setting('tpb.correction')::jsonb,'{text}','"changed"')::text),
  'PT409','matrix_request_conflict','correction request identifier cannot change bytes');

select set_config('tpb.observed2',(clock_timestamp()+interval '1 second')::text,true);
select set_config('tpb.receipt2',jsonb_set(jsonb_set(current_setting('tpb.receipt')::jsonb,
  '{throughEventId}','"$event-2:matrix.invalid"'),'{observedAt}',to_jsonb(current_setting('tpb.observed2')))::text,true);
select set_config('tpb.tmp',atum.company_project_reader_receipt_commit(current_setting('tpb.controller')::uuid,
  repeat('c',64),current_setting('tpb.reader')::uuid,current_setting('tpb.receipt2')::jsonb)::text,true);
select is(atum.company_project_brief_read(current_setting('tpb.owner')::uuid,
  current_setting('tpb.company')::uuid,current_setting('tpb.project')::uuid)->>'coverage','stale',
  'new current source watermark withholds the old brief');
select ok(not (atum.company_project_brief_read(current_setting('tpb.owner')::uuid,
  current_setting('tpb.company')::uuid,current_setting('tpb.project')::uuid) ? 'sections'),
  'stale marker never serializes old prose');
select set_config('tpb.commit2',jsonb_set(jsonb_set(jsonb_set(current_setting('tpb.commit')::jsonb,
  '{observations,0,throughEventId}','"$event-2:matrix.invalid"'),'{observations,0,observedAt}',
  to_jsonb(current_setting('tpb.observed2'))),'{observedAt}',to_jsonb(current_setting('tpb.observed2')))::text,true);
select is(atum.company_project_brief_commit(current_setting('tpb.controller')::uuid,repeat('c',64),
  current_setting('tpb.reader')::uuid,current_setting('tpb.commit2')::jsonb)->>'baseVersion','3',
  'changed exact observation creates one new base after the correction version');
select is(atum.company_project_brief_read(current_setting('tpb.owner')::uuid,
  current_setting('tpb.company')::uuid,current_setting('tpb.project')::uuid)
  #>>'{corrections,0,carried}','true','stable target carries correction lineage into the new base');
select is(atum.company_project_brief_read(current_setting('tpb.owner')::uuid,
  current_setting('tpb.company')::uuid,current_setting('tpb.project')::uuid)->>'coverage','live',
  'new base restores live brief coverage');

select set_config('tpb.tmp',atum.company_project_sources_command(current_setting('tpb.owner')::uuid,
  current_setting('tpb.company')::uuid,current_setting('tpb.project')::uuid,
  jsonb_build_object('requestId',gen_random_uuid(),'operation','withdraw','sourceId',current_setting('tpb.source'),
    'expectedSourceGeneration',1))::text,true);
select is(atum.company_project_brief_read(current_setting('tpb.owner')::uuid,
  current_setting('tpb.company')::uuid,current_setting('tpb.project')::uuid)->>'coverage','empty',
  'withdrawing every source removes brief publication before another read');
select ok(not (atum.company_project_brief_read(current_setting('tpb.owner')::uuid,
  current_setting('tpb.company')::uuid,current_setting('tpb.project')::uuid) ? 'sections'),
  'empty current source set never resurrects retained brief prose');
select throws_ok(format('select atum.company_project_brief_commit(%L,%L,%L,%L)',
  current_setting('tpb.controller'),repeat('c',64),current_setting('tpb.reader'),
  current_setting('tpb.commit2')),'P0001','matrix_denied','old generation cannot publish after withdrawal');
select is((select count(*)::text from information_schema.columns
  where table_schema='atum_private' and table_name like 'company_project_brief%'
    and column_name in ('message_body','file_bytes')),'0','brief schema retains no raw source byte column');

select * from finish();
rollback;
