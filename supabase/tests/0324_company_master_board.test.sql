begin;
create extension if not exists pgtap with schema extensions;
select plan(24);

select ok((select bool_and(relrowsecurity) from pg_class where oid in (
  'atum_private.company_boards'::regclass,'atum_private.company_board_cards'::regclass,
  'atum_private.company_board_card_members'::regclass,'atum_private.company_board_evidence'::regclass,
  'atum_private.company_board_events'::regclass,'atum_private.company_board_requests'::regclass,
  'atum_private.company_board_suppressions'::regclass)),
  'all master-board authority tables are private RLS state');
select is((select count(*)::text from unnest(array[
  'atum.company_board_list(uuid,uuid,jsonb)',
  'atum.company_board_card_read(uuid,uuid,uuid)',
  'atum.company_board_command(uuid,uuid,jsonb)'
]) f where has_function_privilege('service_role',f,'EXECUTE')),'3',
  'service role receives only the three native board entry points');
select ok(not has_table_privilege('service_role','atum_private.company_board_cards','SELECT')
  and not has_function_privilege('authenticated','atum.company_board_list(uuid,uuid,jsonb)','EXECUTE'),
  'ambient roles cannot read board state or call board RPCs');

select set_config('b.owner',atum.matrix_resolve_principal('https://board-0324.invalid','OWNER')->>'principal',true);
select set_config('b.member',atum.matrix_resolve_principal('https://board-0324.invalid','MEMBER')->>'principal',true);
select set_config('b.company1',(atum.company_workspace_command(current_setting('b.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Board One'))#>>'{company,id}'),true);
select set_config('b.company2',(atum.company_workspace_command(current_setting('b.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Board Two'))#>>'{company,id}'),true);
select is((select count(*)::text from atum_private.company_boards
  where company in (current_setting('b.company1')::uuid,current_setting('b.company2')::uuid)),'2',
  'two companies receive exactly one master board each atomically');
insert into atum_private.company_boards(company) values(current_setting('b.company1')::uuid) on conflict do nothing;
select is((select count(*)::text from atum_private.company_boards
  where company=current_setting('b.company1')::uuid),'1','idempotent board backfill creates no duplicate board');

select set_config('b.tmp',atum.company_workspace_command(current_setting('b.owner')::uuid,'invite',
  current_setting('b.company1')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'memberPrincipal',current_setting('b.member'),'role','member'))::text,true);
select set_config('b.invite',atum.company_workspace_command(current_setting('b.member')::uuid,'list',null,'{}')
  #>>'{invitations,0,id}',true);
select set_config('b.tmp',atum.company_workspace_command(current_setting('b.member')::uuid,'accept',
  current_setting('b.company1')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
  'invitationId',current_setting('b.invite')))::text,true);
select set_config('b.owner_ref',atum_private.company_member_ref(current_setting('b.company1')::uuid,
  current_setting('b.owner')::uuid),true);
select set_config('b.member_ref',atum_private.company_member_ref(current_setting('b.company1')::uuid,
  current_setting('b.member')::uuid),true);

select set_config('b.card',gen_random_uuid()::text,true);
select set_config('b.create_request',gen_random_uuid()::text,true);
select set_config('b.create_input',jsonb_build_object('schemaVersion',1,'requestId',current_setting('b.create_request'),
  'operation','create','cardId',current_setting('b.card'),'title','Ship board')::text,true);
select is(atum.company_board_command(current_setting('b.owner')::uuid,current_setting('b.company1')::uuid,
  current_setting('b.create_input')::jsonb)#>>'{card,status}','to_do','human create starts one accepted To do card');
select is(atum.company_board_command(current_setting('b.owner')::uuid,current_setting('b.company1')::uuid,
  current_setting('b.create_input')::jsonb)->>'duplicate','true','exact create replay returns current authorized card');
select is((select count(*)::text from atum_private.company_board_cards where company=current_setting('b.company1')::uuid
  and id=current_setting('b.card')::uuid),'1','exact replay never duplicates a card');
select throws_ok(format('select atum.company_board_command(%L,%L,%L)',current_setting('b.owner'),
  current_setting('b.company1'),jsonb_set(current_setting('b.create_input')::jsonb,'{title}','"Changed"')::text),
  'PT409','matrix_request_conflict','changed intent under one request id conflicts');
select is(jsonb_array_length(atum.company_board_list(current_setting('b.owner')::uuid,
  current_setting('b.company1')::uuid,jsonb_build_object('cursor',null,'projectId',null,'ownerMemberRef',null,
    'due','all','includeArchived',false))->'cards'),
  case when to_regprocedure('atum_private.company_board_welcome_seed(uuid)') is null then 1 else 4 end,
  'board list returns the authorized card beside any installed welcome trio');
select is(jsonb_array_length(atum.company_board_list(current_setting('b.owner')::uuid,
  current_setting('b.company2')::uuid,jsonb_build_object('cursor',null,'projectId',null,'ownerMemberRef',null,
    'due','all','includeArchived',false))->'cards'),
  case when to_regprocedure('atum_private.company_board_welcome_seed(uuid)') is null then 0 else 3 end,
  'the second company has only its own installed welcome trio');

select throws_ok(format('select atum.company_board_command(%L,%L,%L)',current_setting('b.member'),
  current_setting('b.company1'),jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),'operation','patch',
    'cardId',current_setting('b.card'),'expectedCardRevision',1,'patch',jsonb_build_object('status','done'))::text),
  'P0001','matrix_denied','an unassigned ordinary member cannot mark work Done');
select is(atum.company_board_command(current_setting('b.owner')::uuid,current_setting('b.company1')::uuid,
  jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),'operation','patch',
    'cardId',current_setting('b.card'),'expectedCardRevision',1,'patch',jsonb_build_object(
      'owners',jsonb_build_array(current_setting('b.member_ref')),'primaryOwner',current_setting('b.member_ref'),
      'participants','[]'::jsonb)))#>>'{card,primaryOwner}',current_setting('b.member_ref'),
  'owner may assign a currently admitted member');
select is(atum.company_board_command(current_setting('b.member')::uuid,current_setting('b.company1')::uuid,
  jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),'operation','patch',
    'cardId',current_setting('b.card'),'expectedCardRevision',2,'patch',jsonb_build_object('status','done')))
  #>>'{card,status}','done','the current assignee can explicitly mark the exact card Done');
select ok((select completion_authority#>>'{kind}'='assignee' from atum_private.company_board_events
  where company=current_setting('b.company1')::uuid and card=current_setting('b.card')::uuid
    and changes@>'[{"field":"status","after":{"field":"status","value":"done"}}]'::jsonb),
  'Done audit retains the assignee human authority');

select set_config('b.undo_card',gen_random_uuid()::text,true);
select set_config('b.tmp',atum.company_board_command(current_setting('b.owner')::uuid,current_setting('b.company1')::uuid,
  jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),'operation','create',
    'cardId',current_setting('b.undo_card'),'title','Undo target'))::text,true);
select set_config('b.patch_request',gen_random_uuid()::text,true);
select set_config('b.tmp',atum.company_board_command(current_setting('b.owner')::uuid,current_setting('b.company1')::uuid,
  jsonb_build_object('schemaVersion',1,'requestId',current_setting('b.patch_request'),'operation','patch',
    'cardId',current_setting('b.undo_card'),'expectedCardRevision',1,'patch',jsonb_build_object('status','in_progress')))::text,true);
select set_config('b.patch_event',(select id::text from atum_private.company_board_events
  where company=current_setting('b.company1')::uuid and card=current_setting('b.undo_card')::uuid
    and request=current_setting('b.patch_request')::uuid),true);
select is(atum.company_board_command(current_setting('b.owner')::uuid,current_setting('b.company1')::uuid,
  jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),'operation','undo',
    'cardId',current_setting('b.undo_card'),'expectedCardRevision',2,'targetEventId',current_setting('b.patch_event')))
  #>>'{card,status}','to_do','Undo applies a compensating mutation to unchanged fields');
select is((select count(*)::text from atum_private.company_board_events
  where company=current_setting('b.company1')::uuid and card=current_setting('b.undo_card')::uuid),'3',
  'Undo preserves create, patch and compensating audit events');
select throws_ok(format('update atum_private.company_board_events set operation=%L where id=%L','patch',
  current_setting('b.patch_event')),'P0001','matrix_denied','append-only event history cannot be rewritten');

select set_config('b.private',(atum.company_channel_command_v14(current_setting('b.owner')::uuid,
  current_setting('b.company1')::uuid,null,jsonb_build_object('requestId',gen_random_uuid(),'operation','create',
  'displayName','Restricted','visibility','private'))#>>'{channelId}'),true);
select set_config('b.agent',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('b.agent')::uuid,'agent');
insert into atum_private.company_board_cards(company,board,id,display_key,title,status,publication_kind,
  publication_channel,publication_admission_generation,publication_scope_digest,conversation_thread,
  field_provenance,origin,created_actor,initiating_member,updated_actor)
select current_setting('b.company1')::uuid,b.id,gen_random_uuid(),'tsk_RESTRICTED1','Restricted launch','suggested',
  'channel',current_setting('b.private')::uuid,1,repeat('a',64),'$restricted:board.test',
  jsonb_build_object('title','{}'::jsonb,'description',null,'owners','{}'::jsonb,'due','{}'::jsonb,
    'status','{}'::jsonb,'projectTag',null),'cos',current_setting('b.agent')::uuid,
  current_setting('b.owner')::uuid,current_setting('b.agent')::uuid
from atum_private.company_boards b where b.company=current_setting('b.company1')::uuid;
select set_config('b.restricted_card',(select id::text from atum_private.company_board_cards
  where company=current_setting('b.company1')::uuid and display_key='tsk_RESTRICTED1'),true);
select is(jsonb_array_length(atum.company_board_list(current_setting('b.member')::uuid,
  current_setting('b.company1')::uuid,jsonb_build_object('cursor',null,'projectId',null,'ownerMemberRef',null,
    'due','all','includeArchived',false))->'cards'),
  case when to_regprocedure('atum_private.company_board_welcome_seed(uuid)') is null then 2 else 5 end,
  'restricted-channel card is absent before list pagination and counts for a non-member');
select throws_ok(format('select atum.company_board_card_read(%L,%L,%L)',current_setting('b.member'),
  current_setting('b.company1'),current_setting('b.restricted_card')),
  'P0001','matrix_not_found','restricted card title is unavailable by guessed UUID');
select is(atum.company_board_card_read(current_setting('b.owner')::uuid,current_setting('b.company1')::uuid,
  current_setting('b.restricted_card')::uuid)->>'title','Restricted launch',
  'the admitted private-channel owner can read the restricted card');

update atum_private.company_memberships set state='removed',accepted_at=null
  where company=current_setting('b.company1')::uuid and member=current_setting('b.member')::uuid;
select is(jsonb_array_length(atum.company_board_card_read(current_setting('b.owner')::uuid,
  current_setting('b.company1')::uuid,current_setting('b.card')::uuid)->'owners'),0,
  'offboarding leaves the card visibly unassigned without moving company work');
select throws_ok(format('select atum.company_board_list(%L,%L,%L)',current_setting('b.member'),
  current_setting('b.company1'),jsonb_build_object('cursor',null,'projectId',null,'ownerMemberRef',null,
    'due','all','includeArchived',false)::text),'P0001','matrix_denied',
  'offboarding immediately blocks former-member board reads');
select ok((select company=current_setting('b.company1')::uuid from atum_private.company_boards
  where id=(select board from atum_private.company_board_cards where id=current_setting('b.card')::uuid)),
  'board authority remains company-owned after member removal');

select * from finish();
rollback;
