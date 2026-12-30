begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(13);
\ir fixtures/0467_company_host.seed.sql

create temp table channel_task as
select jsonb_build_object('kind','owner_turn','room',cr.room,'event','$task') as source,
  jsonb_build_object('schemaVersion',1,'operation','propose','requestId',gen_random_uuid(),
    'companyId',c.company,'channelId',c.id,'eventId','$task','actionDigest',repeat('a',64),
    'cardId',null,'expectedCardRevision',null,'proposal',jsonb_build_object('title','Send the launch notes',
      'status','to_do','owners',jsonb_build_array(ref),'primaryOwner',ref)) as input,
  jsonb_build_object('nativeCompanyTask',true,'acceptanceKind','explicit_self','admissionGeneration',a.generation,
    'agentPrincipal',current_setting('d0.agent'),'at','2026-11-21T10:00:00Z',
    'authorityGeneration',w.generation,'channelGeneration',c.generation,'channelId',c.id,
    'companyId',c.company,'eventId','$task','factsStreamPosition',1,'observedStreamPosition',1,
    'memberPrincipal',a.member,'memberRef',ref,'revisionEventId',null,'scopeDigest',repeat('d',64),
    'threadRootEventId','$thread') as verified
from atum_private.company_channels c
join atum_private.company_workspaces w on w.principal=c.company
join atum_private.company_channel_rooms cr on cr.company=c.company and cr.channel=c.id
join atum_private.company_channel_admissions a on a.company=c.company and a.channel=c.id
cross join lateral atum_private.company_member_ref(c.company,a.member) ref
where c.id=current_setting('d0.channel')::uuid and a.member=current_setting('d0.member')::uuid;

create function pg_temp.create_task(patch_input jsonb default '{}', patch_facts jsonb default '{}',
  patch_source jsonb default '{}') returns jsonb language sql as $$
  select atum.company_host_execute('d0-company-runtime',
    jsonb_build_object('profile','atum.company-host/1','binding',current_setting('d0.binding')::jsonb,
      'processCredentialId',repeat('a',64),'operationId','native-turn','effectId','create-task',
      'source',source||patch_source,'call',jsonb_build_object('operation','board.evidence','payload',input||patch_input)),
    verified||patch_facts) from channel_task
$$;

-- Enrollment, never an optional client proof marker, selects the billing fence.
insert into atum_private.s2_company_turn_tariffs
select current_setting('d0.agent')::uuid, source->>'room', 0 from channel_task;
select throws_ok($$select pg_temp.create_task()$$,'P0001','matrix_denied',
 'Enrolled pilot cannot omit nativeCompanyPilot to bypass its turn reservation');
delete from atum_private.s2_company_turn_tariffs where agent=current_setting('d0.agent')::uuid;

select ok(not has_function_privilege('service_role',
  'atum_private.company_channel_task_receipt(jsonb,jsonb,jsonb,jsonb)','execute'),
  'Only the checked dispatcher can use the task receipt helper');
select throws_ok($$select pg_temp.create_task(patch_source=>'{"room":"!foreign:company-host.invalid"}')$$,
  'P0001','matrix_denied','Wrong bound room denied inside the transaction');
select throws_ok($$select pg_temp.create_task(patch_facts=>'{"admissionGeneration":999}')$$,
  'P0001','matrix_denied','Stale channel admission denied inside the transaction');
select throws_ok($$select pg_temp.create_task(jsonb_build_object('proposal',
  input->'proposal'||jsonb_build_object('primaryOwner',repeat('a',43)))) from channel_task$$,
  'P0001','matrix_denied','Caller cannot choose another assignee');

create temp table task_before as
select revision from atum_private.company_boards where company=current_setting('d0.company')::uuid;
create temp table task_result as select pg_temp.create_task() as result;
select is((select result->>'state' from task_result),'applied','Ordinary member writes through the native board dispatcher');
select is((select result#>>'{card,status}' from task_result),'to_do','The approved self-assignment enters To Do');
select is((select result#>>'{card,primaryOwner}' from task_result),(select verified->>'memberRef' from channel_task),
  'The verified human owns the task');
select ok(exists(select 1 from atum_private.company_board_events e join task_result r
  on e.card=(r.result#>>'{card,cardId}')::uuid
  where e.origin='cos' and e.actor=current_setting('d0.agent')::uuid
    and e.initiating_human_event->>'eventId'='$task'), 'The board attributes the effect to CoS and cites the human event');

select is(pg_temp.create_task(patch_facts=>'{"factsStreamPosition":2}')#>>'{card,cardId}',
  (select result#>>'{card,cardId}' from task_result),'Lost acknowledgement recovers the original card with refreshed observations');
select throws_ok($$select pg_temp.create_task(jsonb_build_object('proposal',input->'proposal'||'{"title":"Changed request"}')) from channel_task$$,
  'PT409','matrix_request_conflict','Same source request with a different title conflicts');
select is((select b.revision-t.revision from atum_private.company_boards b cross join task_before t
  where b.company=current_setting('d0.company')::uuid),1::bigint,'Retries advance the board exactly once');
update atum_private.company_memberships set admission_epoch=admission_epoch+1
  where company=current_setting('d0.company')::uuid and member=current_setting('d0.member')::uuid;
select throws_ok($$select pg_temp.create_task()$$,'P0001','matrix_denied',
  'Changed membership epoch denies a previously committed receipt');
select * from finish();
rollback;
