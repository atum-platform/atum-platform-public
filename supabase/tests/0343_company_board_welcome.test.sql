begin;
create extension if not exists pgtap with schema extensions;
select plan(41);

select ok(exists(select 1 from information_schema.columns
    where table_schema='atum_private' and table_name='company_board_cards'
      and column_name='welcome' and data_type='boolean' and is_nullable='NO'),
  'welcome is private server state on ordinary company board cards');
select ok(has_function_privilege('service_role','atum.company_board_command(uuid,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('authenticated','atum.company_board_command(uuid,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('service_role',
    'atum_private.company_board_welcome_seed(uuid)','EXECUTE'),
  'only the existing service-only board command remains callable');
select is((select count(*)::text from pg_constraint where conname=any(array[
    'company_board_cards_company_board_fkey',
    'company_board_card_members_company_card_fkey',
    'company_board_evidence_company_card_fkey',
    'company_board_events_company_board_fkey',
    'company_board_events_company_card_fkey',
    'company_board_requests_company_card_fkey',
    'company_board_suppressions_company_card_fkey',
    'company_board_suppressions_event_fkey',
    'company_board_channel_checkpoints_company_board_fkey',
    'company_board_evidence_requests_company_board_fkey',
    'company_board_evidence_requests_company_card_fkey',
    'company_board_reminder_occurrences_company_board_fkey',
    'company_board_reminder_occurrences_company_card_fkey']) and confdeltype='c'),'13',
  'the complete board graph cascades only from its board or card parent');

create temporary table pg_temp.welcome_baseline on commit drop as
select
  (select count(*) from atum_private.company_board_reminder_occurrences) reminders,
  (select count(*) from atum_private.company_ai_runs) ai_runs,
  (select count(*) from atum_private.company_funding_reservations) reservations,
  (select count(*) from ledger.holds) holds,
  (select count(*) from ledger.operations) operations;

select set_config('w.vi_owner',atum.matrix_resolve_principal(
  'https://welcome-0343.invalid','VI_OWNER')->>'principal',true);
select set_config('w.en_owner',atum.matrix_resolve_principal(
  'https://welcome-0343.invalid','EN_OWNER')->>'principal',true);
select set_config('w.default_owner',atum.matrix_resolve_principal(
  'https://welcome-0343.invalid','DEFAULT_OWNER')->>'principal',true);
select set_config('w.member',atum.matrix_resolve_principal(
  'https://welcome-0343.invalid','MEMBER')->>'principal',true);

insert into atum_private.app_bot_consents(
  principal,app_id,disclosure_version,locale,accepted_via)
select current_setting('w.vi_owner')::uuid,app_id,disclosure_version,'vi','desktop'
from atum_private.app_bots where slug='moon';
insert into atum_private.app_bot_consents(
  principal,app_id,disclosure_version,locale,accepted_via)
select current_setting('w.en_owner')::uuid,app_id,disclosure_version,'en','desktop'
from atum_private.app_bots where slug='moon';

select set_config('w.vi_request',gen_random_uuid()::text,true);
select set_config('w.vi_company',(atum.company_workspace_command(
  current_setting('w.vi_owner')::uuid,'create',null,jsonb_build_object(
    'requestId',current_setting('w.vi_request'),'displayName','Công ty Việt'))#>>'{company,id}'),true);
select set_config('w.en_company',(atum.company_workspace_command(
  current_setting('w.en_owner')::uuid,'create',null,jsonb_build_object(
    'requestId',gen_random_uuid(),'displayName','English Company'))#>>'{company,id}'),true);
select set_config('w.default_company',(atum.company_workspace_command(
  current_setting('w.default_owner')::uuid,'create',null,jsonb_build_object(
    'requestId',gen_random_uuid(),'displayName','No Locale Company'))#>>'{company,id}'),true);

select is((select count(*)::text from atum_private.company_board_cards
  where company=current_setting('w.vi_company')::uuid),'3',
  'a Vietnamese-locale company starts with exactly three welcome cards');
select is((select count(*)::text from atum_private.company_board_cards
  where company=current_setting('w.en_company')::uuid),'3',
  'an English-locale company starts with exactly three welcome cards');
select is((select count(*)::text from atum_private.company_board_cards
  where company=current_setting('w.default_company')::uuid),'3',
  'a company with no known locale defaults to three Vietnamese welcome cards');
select results_eq($actual$
    select status,title from atum_private.company_board_cards
    where company=current_setting('w.vi_company')::uuid order by status,title
  $actual$,$expected$
    values
      ('suggested'::text,'Ví dụ: một việc Trưởng ban tham mưu nghe được trong kênh'::text),
      ('to_do'::text,'Cách dùng bảng này'::text),
      ('to_do'::text,'Cách dùng không gian công ty'::text)
    order by 1,2
  $expected$,'Vietnamese welcome/2 cards have the intended statuses and titles');
select results_eq($actual$
    select status,title from atum_private.company_board_cards
    where company=current_setting('w.en_company')::uuid order by status,title
  $actual$,$expected$
    values
      ('suggested'::text,'Example: a task the Chief of Staff picked up from a channel'::text),
      ('to_do'::text,'How to use this board'::text),
      ('to_do'::text,'How to use your company space'::text)
    order by 1,2
  $expected$,'English welcome/2 cards have the intended statuses and titles');
select is((select title from atum_private.company_board_cards
    where company=current_setting('w.default_company')::uuid
      and id=md5('atum.company-board.welcome/2:card:'||current_setting('w.default_company')||':getting_started')::uuid),
  'Cách dùng không gian công ty','unknown locale uses the Vietnamese fallback copy');
select is((select description from atum_private.company_board_cards
    where company=current_setting('w.vi_company')::uuid
      and id=md5('atum.company-board.welcome/2:card:'||current_setting('w.vi_company')||':how_to')::uuid),
  E'Kéo thẻ giữa các cột.\nTrưởng ban tham mưu đưa việc nghe được trong các kênh vào Đề xuất; hãy nhận những việc bạn muốn.\n@nhắc tên ai đó để giao việc.\nViệc có hạn sẽ được nhắc một lần trong luồng gốc.',
  'Vietnamese how-to copy is four short lines');
select is((select description from atum_private.company_board_cards
    where company=current_setting('w.en_company')::uuid
      and id=md5('atum.company-board.welcome/2:card:'||current_setting('w.en_company')||':how_to')::uuid),
  E'Drag cards between columns.\nThe Chief of Staff adds tasks it hears in your channels to Suggested; accept the ones you want.\n@mention someone to give them a task.\nDue dates get one reminder in the original thread.',
  'English how-to copy is four short lines');
select ok((select bool_and(array_length(regexp_split_to_array(description,E'\n'),1)<=4
      and char_length(description)<=500)
    from atum_private.company_board_cards
    where company in (current_setting('w.vi_company')::uuid,current_setting('w.en_company')::uuid,
      current_setting('w.default_company')::uuid)),
  'every welcome body remains short and no body exceeds four lines');
select ok((select bool_and(c.welcome and c.origin='cos' and c.created_actor=j.agent
      and c.updated_actor=j.agent and c.publication_kind='company')
    from atum_private.company_board_cards c
    join atum_private.company_ai_identity_jobs j on j.company=c.company
    where c.company in (current_setting('w.vi_company')::uuid,current_setting('w.en_company')::uuid,
      current_setting('w.default_company')::uuid)),
  'every welcome card is an ordinary company card authored by its Chief of Staff');
select ok((select bool_and(e.operation='create' and e.origin='cos' and e.actor=c.created_actor
      and e.card_revision=1 and c.field_provenance#>>'{title,references,0,eventId}'=e.id::text)
    from atum_private.company_board_cards c
    join atum_private.company_board_events e on e.company=c.company and e.card=c.id
    where c.company in (current_setting('w.vi_company')::uuid,current_setting('w.en_company')::uuid,
      current_setting('w.default_company')::uuid)),
  'welcome cards retain ordinary append-only create events and field provenance');
select is((select count(*)::text from atum_private.company_board_events e
    where e.company in (current_setting('w.vi_company')::uuid,current_setting('w.en_company')::uuid,
      current_setting('w.default_company')::uuid)),'9',
  'three companies receive exactly three welcome create events each');
select throws_ok(format('delete from atum_private.company_board_events where company=%L',
  current_setting('w.en_company')),'P0001','matrix_denied',
  'direct board-event deletion remains forbidden while its board is live');
select throws_ok(format('delete from atum_private.company_board_cards where company=%L',
  current_setting('w.en_company')),'P0001','matrix_denied',
  'direct card deletion cannot use the child cascade to erase live-board history');
select is((select count(*)::text from jsonb_array_elements(atum.company_board_list(
    current_setting('w.en_owner')::uuid,current_setting('w.en_company')::uuid,
    jsonb_build_object('cursor',null,'projectId',null,'ownerMemberRef',null,'due','all','includeArchived',false))->'cards') card
    where card#>>'{createdBy,kind}'='cos'),'3',
  'the frozen board document projects all welcome authors as Chief of Staff');

select set_config('w.tmp',atum.company_workspace_command(
  current_setting('w.vi_owner')::uuid,'create',null,jsonb_build_object(
    'requestId',current_setting('w.vi_request'),'displayName','Công ty Việt'))::text,true);
select is((select count(*)::text from atum_private.company_board_cards
  where company=current_setting('w.vi_company')::uuid),'3',
  'exact company-create replay does not duplicate welcome cards');
select is(atum_private.company_board_welcome_seed(current_setting('w.vi_company')::uuid)::text,'0',
  'explicit seed replay is a no-op once a board has cards');
insert into atum_private.company_boards(company)
values(current_setting('w.vi_company')::uuid) on conflict(company) do nothing;
select is((select count(*)::text from atum_private.company_board_cards
  where company=current_setting('w.vi_company')::uuid),'3',
  'idempotent board creation does not refire the welcome seed');

alter table atum_private.company_boards disable trigger company_board_welcome_seed;
alter table atum_private.company_channels disable trigger company_onboarding_channel_insert;
select set_config('w.empty_owner',atum.matrix_resolve_principal(
  'https://welcome-0343.invalid','EMPTY_OWNER')->>'principal',true);
select set_config('w.used_owner',atum.matrix_resolve_principal(
  'https://welcome-0343.invalid','USED_OWNER')->>'principal',true);
select set_config('w.empty_company',(atum.company_workspace_command(
  current_setting('w.empty_owner')::uuid,'create',null,jsonb_build_object(
    'requestId',gen_random_uuid(),'displayName','Empty Before Backfill'))#>>'{company,id}'),true);
select set_config('w.used_company',(atum.company_workspace_command(
  current_setting('w.used_owner')::uuid,'create',null,jsonb_build_object(
    'requestId',gen_random_uuid(),'displayName','Used Before Backfill'))#>>'{company,id}'),true);
alter table atum_private.company_channels enable trigger company_onboarding_channel_insert;
alter table atum_private.company_boards enable trigger company_board_welcome_seed;
insert into atum_private.company_board_cards(
  company,board,id,display_key,title,status,publication_kind,field_provenance,origin,
  created_actor,updated_actor,archived)
select current_setting('w.used_company')::uuid,b.id,gen_random_uuid(),'tsk_USED0343',
  'Archived before welcome migration','to_do','company','{}'::jsonb,'human',
  current_setting('w.used_owner')::uuid,current_setting('w.used_owner')::uuid,true
from atum_private.company_boards b where b.company=current_setting('w.used_company')::uuid;
select is(atum_private.company_board_welcome_seed(current_setting('w.empty_company')::uuid)::text,'3',
  'one-time backfill seeds a board with zero cards ever');
select is((select count(*)::text from atum_private.company_board_cards
  where company=current_setting('w.empty_company')::uuid and welcome),'3',
  'the empty historical board receives the complete trio');
select is(atum_private.company_board_welcome_seed(current_setting('w.used_company')::uuid)::text,'0',
  'one-time backfill skips a board that already has an archived card');
select is((select count(*)::text from atum_private.company_board_cards
  where company=current_setting('w.used_company')::uuid and not welcome and archived),'1',
  'the previously used board remains unchanged');
select is(atum_private.company_board_welcome_seed(current_setting('w.empty_company')::uuid)::text,'0',
  'backfill replay does not duplicate the newly seeded trio');

select set_config('w.tmp',atum.company_workspace_command(current_setting('w.vi_owner')::uuid,'invite',
  current_setting('w.vi_company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
    'memberPrincipal',current_setting('w.member'),'role','member'))::text,true);
select set_config('w.invite',atum.company_workspace_command(current_setting('w.member')::uuid,
  'list',null,'{}')#>>'{invitations,0,id}',true);
select set_config('w.tmp',atum.company_workspace_command(current_setting('w.member')::uuid,'accept',
  current_setting('w.vi_company')::uuid,jsonb_build_object('requestId',gen_random_uuid(),
    'invitationId',current_setting('w.invite')))::text,true);
select set_config('w.card',(select id::text from atum_private.company_board_cards
  where company=current_setting('w.vi_company')::uuid
    and id=md5('atum.company-board.welcome/2:card:'||current_setting('w.vi_company')||':how_to')::uuid),true);
select ok((atum.company_board_card_read(current_setting('w.member')::uuid,
    current_setting('w.vi_company')::uuid,current_setting('w.card')::uuid)->>'canArchive')::boolean,
  'an ordinary active member may archive a welcome card');
select set_config('w.archive_request',gen_random_uuid()::text,true);
select set_config('w.archive_input',jsonb_build_object('schemaVersion',1,
  'requestId',current_setting('w.archive_request'),'operation','archive',
  'cardId',current_setting('w.card'),'expectedCardRevision',1,'archived',true)::text,true);
select is(atum.company_board_command(current_setting('w.member')::uuid,
  current_setting('w.vi_company')::uuid,current_setting('w.archive_input')::jsonb)#>>'{card,archived}',
  'true','an ordinary member can permanently archive the welcome card');
select is(atum.company_board_command(current_setting('w.member')::uuid,
  current_setting('w.vi_company')::uuid,current_setting('w.archive_input')::jsonb)->>'duplicate',
  'true','welcome archive exact replay returns the durable archived card');
select is(atum_private.company_board_welcome_seed(current_setting('w.vi_company')::uuid)::text,'0',
  'archiving never causes the welcome card to be reseeded');
select is((select count(*)::text||'/'||count(*) filter(where archived)::text
  from atum_private.company_board_cards where company=current_setting('w.vi_company')::uuid),
  '3/1','archive preserves three durable card receipts with one hidden');
select throws_ok(format('select atum.company_board_command(%L,%L,%L)',current_setting('w.member'),
  current_setting('w.vi_company'),jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),
    'operation','archive','cardId',current_setting('w.card'),'expectedCardRevision',2,'archived',false)::text),
  'P0001','matrix_denied','a welcome archive cannot be reversed');
select set_config('w.archive_event',(select id::text from atum_private.company_board_events
  where company=current_setting('w.vi_company')::uuid and card=current_setting('w.card')::uuid
    and request=current_setting('w.archive_request')::uuid),true);
select throws_ok(format('select atum.company_board_command(%L,%L,%L)',current_setting('w.member'),
  current_setting('w.vi_company'),jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),
    'operation','undo','cardId',current_setting('w.card'),'expectedCardRevision',2,
    'targetEventId',current_setting('w.archive_event'))::text),
  'P0001','matrix_denied','Undo cannot resurrect a permanently archived welcome card');
select throws_ok(format('delete from atum_private.company_board_suppressions where company=%L',
  current_setting('w.vi_company')),'P0001','matrix_denied',
  'direct suppression deletion remains forbidden while its board is live');

select is((select count(*)-(select reminders from pg_temp.welcome_baseline)
    from atum_private.company_board_reminder_occurrences),0::bigint,
  'welcome cards create no due or overdue reminder occurrence');
select is((select count(*)-(select ai_runs from pg_temp.welcome_baseline)
    from atum_private.company_ai_runs),0::bigint,
  'welcome seeding creates no Company AI model run');
select is((select count(*)-(select reservations from pg_temp.welcome_baseline)
    from atum_private.company_funding_reservations),0::bigint,
  'welcome seeding reserves no company wallet funds');
select is((select (select count(*) from ledger.holds)-(select holds from pg_temp.welcome_baseline))::text
    ||'/'||((select count(*) from ledger.operations)-(select operations from pg_temp.welcome_baseline))::text,
  '0/0','welcome seeding creates no ledger hold, charge or operation');
select lives_ok(format('delete from atum_private.company_boards where company=%L',
  current_setting('w.empty_company')),
  'deleting the whole board cascades its welcome cards and append-only events');
select is((select count(*)::text from (
    select id from atum_private.company_board_cards where company=current_setting('w.empty_company')::uuid
    union all
    select id from atum_private.company_board_events where company=current_setting('w.empty_company')::uuid
    union all
    select card from atum_private.company_board_suppressions where company=current_setting('w.empty_company')::uuid
  ) retained),'0','whole-board teardown leaves no card, event or suppression child');
select throws_ok(format('delete from atum_private.company_board_events where company=%L',
  current_setting('w.vi_company')),'P0001','matrix_denied',
  'ordinary direct history deletion is still refused after another board teardown');

select * from finish();
rollback;
