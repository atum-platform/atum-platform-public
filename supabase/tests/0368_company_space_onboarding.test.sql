begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

select ok((select bool_and(relrowsecurity) from pg_class where oid in (
  'atum_private.company_onboarding_welcomes'::regclass)),
  'welcome intents are private RLS state');
select ok(not has_table_privilege('service_role','atum_private.company_onboarding_welcomes','SELECT'),
  'service role has no ambient welcome-intent read');
select is((select count(*)::text from unnest(array[
  'atum.company_onboarding_welcome_work(uuid,text,uuid)',
  'atum.company_onboarding_welcome_commit(uuid,text,jsonb)'
]) signature where has_function_privilege('service_role',signature,'EXECUTE')),'2',
  'the controller receives only the work and commit entry points');
select is(atum_private.company_onboarding_locale_normalize('zh_TW'),'zh-hant',
  'traditional Chinese locale forms canonicalize');
select is(atum_private.company_onboarding_locale_normalize('zh-CN'),'zh',
  'simplified Chinese locale forms canonicalize');
select is(atum_private.company_onboarding_locale_normalize('en-US'),'en',
  'English language-region forms canonicalize');

select set_config('o.issuer','https://onboarding-0368.invalid/'||gen_random_uuid(),true);
select set_config('o.owner',atum.matrix_resolve_principal(current_setting('o.issuer'),'OWNER')->>'principal',true);
select set_config('o.english_owner',atum.matrix_resolve_principal(
  current_setting('o.issuer'),'ENGLISH_OWNER')->>'principal',true);
insert into atum_private.company_creation_allowlist(principal,note)
values
  (current_setting('o.owner')::uuid,'0368 no-consent test'),
  (current_setting('o.english_owner')::uuid,'0368 English-consent test');
insert into atum_private.app_bot_consents(
  principal,app_id,disclosure_version,locale,accepted_via)
select current_setting('o.english_owner')::uuid,app_id,disclosure_version,'en','desktop'
from atum_private.app_bots where slug='moon';

-- An old company models SKINEXA / [Kiểm tra] Atum A: it receives only the
-- channel backfill and retains welcome/1 board cards with no public greeting.
select set_config('o.old_company',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('o.old_company')::uuid,'organization');
insert into atum_private.company_workspaces(
  principal,issuer,display_name,created_by,owner,onboarding_seed_version,onboarding_locale)
values(current_setting('o.old_company')::uuid,current_setting('o.issuer'),'Existing Company',
  current_setting('o.owner')::uuid,current_setting('o.owner')::uuid,1,'vi');
insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at,admission_epoch)
values(current_setting('o.old_company')::uuid,current_setting('o.owner')::uuid,'admin','active',
  current_setting('o.owner')::uuid,clock_timestamp(),1);
insert into atum_private.company_channels(company,display_name,visibility,state,created_by,system_key)
values(current_setting('o.old_company')::uuid,'general','public','provisioning',current_setting('o.owner')::uuid,'default');
select is((select count(*)::text from atum_private.company_channels
  where company=current_setting('o.old_company')::uuid),'2',
  'an existing company has exactly general plus the random-channel backfill');
select is((select display_name from atum_private.company_channels
  where company=current_setting('o.old_company')::uuid and onboarding_role='random'),'linhtinh',
  'the Vietnamese backfill is #linhtinh');
select is((select count(*)::text from atum_private.company_onboarding_welcomes
  where company=current_setting('o.old_company')::uuid),'0',
  'existing companies receive no welcome spam');
select ok(exists(select 1 from atum_private.company_board_cards
    where company=current_setting('o.old_company')::uuid
      and id=md5('atum.company-board.welcome/1:card:'||current_setting('o.old_company')||':ready')::uuid)
  and not exists(select 1 from atum_private.company_board_cards
    where company=current_setting('o.old_company')::uuid
      and id=md5('atum.company-board.welcome/2:card:'||current_setting('o.old_company')||':getting_started')::uuid),
  'existing boards remain byte-for-byte welcome/1 instead of being reseeded');

select set_config('o.old_random',atum_private.company_onboarding_random_channel(
  current_setting('o.old_company')::uuid)::text,true);
select set_config('o.old_random_retry',atum_private.company_onboarding_random_channel(
  current_setting('o.old_company')::uuid)::text,true);
select is(current_setting('o.old_random'),current_setting('o.old_random_retry'),
  'backfill retry returns the same random channel');
select is((select count(*)::text from atum_private.company_channels
  where company=current_setting('o.old_company')::uuid and onboarding_role='random'),'1',
  'backfill retry cannot duplicate the random channel');
select is((select count(*)::text from atum_private.company_channel_admissions
  where company=current_setting('o.old_company')::uuid
    and channel=current_setting('o.old_random')::uuid and state='active'),'1',
  'the backfilled channel receives default-channel admission');
insert into atum_private.company_channels(company,display_name,visibility,state,created_by)
select current_setting('o.old_company')::uuid,'ordinary-'||lpad(g::text,3,'0'),'public','active',
  current_setting('o.owner')::uuid from generate_series(1,100) g;
select is((select count(*)::text from atum_private.company_channels
  where company=current_setting('o.old_company')::uuid and system_key is null and onboarding_role is null),'100',
  'both onboarding defaults leave all 100 user-creatable channel slots available');
select throws_ok(format('insert into atum_private.company_channels(company,display_name,visibility,state,created_by)
  values(%L,%L,%L,%L,%L)',current_setting('o.old_company'),'ordinary-101','public','active',current_setting('o.owner')),
  'PT409','channel_limit_reached','the 101st user-created channel remains refused');

select set_config('o.adopt_company',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('o.adopt_company')::uuid,'organization');
insert into atum_private.company_workspaces(
  principal,issuer,display_name,created_by,owner,onboarding_seed_version,onboarding_locale)
values(current_setting('o.adopt_company')::uuid,current_setting('o.issuer'),'Existing Random Company',
  current_setting('o.owner')::uuid,current_setting('o.owner')::uuid,1,'vi');
insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at,admission_epoch)
values(current_setting('o.adopt_company')::uuid,current_setting('o.owner')::uuid,'admin','active',
  current_setting('o.owner')::uuid,clock_timestamp(),1);
select set_config('o.preexisting_random',gen_random_uuid()::text,true);
insert into atum_private.company_channels(id,company,display_name,visibility,state,created_by)
values(current_setting('o.preexisting_random')::uuid,current_setting('o.adopt_company')::uuid,
  'linhtinh','public','active',current_setting('o.owner')::uuid);
select is(atum_private.company_onboarding_random_channel(current_setting('o.adopt_company')::uuid)::text,
  current_setting('o.preexisting_random'),'backfill adopts an existing #linhtinh instead of replacing it');
select is((select count(*)::text from atum_private.company_channels
  where company=current_setting('o.adopt_company')::uuid and lower(display_name) in ('linhtinh','random')),'1',
  'backfill never duplicates a pre-existing random channel');

-- A company created through the real current command gets both channels,
-- welcome/2 and exactly one pending creation welcome in the same transaction.
select set_config('o.request',gen_random_uuid()::text,true);
select set_config('o.created',atum.company_workspace_command_v11(current_setting('o.owner')::uuid,'create',null,
  jsonb_build_object('requestId',current_setting('o.request'),'displayName','New Company'))::text,true);
select set_config('o.company',current_setting('o.created')::jsonb#>>'{company,id}',true);
select is((select onboarding_seed_version::text from atum_private.company_workspaces
  where principal=current_setting('o.company')::uuid),'2','new companies persist welcome/2 eligibility');
select is((select onboarding_locale from atum_private.company_workspaces
  where principal=current_setting('o.company')::uuid),'vi',
  'a creator without locale consent defaults to Vietnamese');
select is((select count(*)::text from atum_private.company_channels
  where company=current_setting('o.company')::uuid),'2','new company gets #chung plus #linhtinh');
select is((select display_name from atum_private.company_channels
  where company=current_setting('o.company')::uuid and system_key='default'),'general',
  'the current logical #chung/#general channel remains unchanged');
select is((select display_name from atum_private.company_channels
  where company=current_setting('o.company')::uuid and onboarding_role='random'),'linhtinh',
  'the new Vietnamese random channel is localized');
select is((select count(*)::text from atum_private.company_board_cards
  where company=current_setting('o.company')::uuid),'3','welcome/2 seeds exactly three starter cards');
select is((select jsonb_array_length(checklist)::text from atum_private.company_board_cards
  where company=current_setting('o.company')::uuid
    and id=md5('atum.company-board.welcome/2:card:'||current_setting('o.company')||':getting_started')::uuid),'5',
  'the starter card has five native board/1.1 checklist items');
select is((select title from atum_private.company_board_cards
  where company=current_setting('o.company')::uuid
    and id=md5('atum.company-board.welcome/2:card:'||current_setting('o.company')||':getting_started')::uuid),
  'Cách dùng không gian công ty','the Vietnamese starter title is exact');
select results_eq($actual$
    select status,title from atum_private.company_board_cards
    where company=current_setting('o.company')::uuid order by status,title
  $actual$,$expected$
    values
      ('suggested'::text,'Ví dụ: một việc Trưởng ban tham mưu nghe được trong kênh'::text),
      ('to_do'::text,'Cách dùng bảng này'::text),
      ('to_do'::text,'Cách dùng không gian công ty'::text)
    order by 1,2
  $expected$,'a creator without locale consent receives all Vietnamese welcome/2 cards');
select ok(not exists(select 1 from atum_private.company_board_cards
  where company=current_setting('o.company')::uuid
    and id=md5('atum.company-board.welcome/2:card:'||current_setting('o.company')||':ready')::uuid),
  'welcome/2 does not recreate the retired ready role');
select is((select count(*)::text from atum_private.company_onboarding_welcomes
  where company=current_setting('o.company')::uuid and state='pending'),'1',
  'new company creation persists exactly one welcome intent');

select set_config('o.replay',atum.company_workspace_command_v11(current_setting('o.owner')::uuid,'create',null,
  jsonb_build_object('requestId',current_setting('o.request'),'displayName','New Company'))::text,true);
select is(current_setting('o.replay')::jsonb#>>'{company,id}',current_setting('o.company'),
  'company creation retry returns the same company');
select is((select count(*)::text from atum_private.company_channels
  where company=current_setting('o.company')::uuid),'2','creation retry creates no duplicate channels');
select is((select count(*)::text from atum_private.company_onboarding_welcomes
  where company=current_setting('o.company')::uuid),'1','creation retry creates no duplicate welcome');

-- English localization must come from the real creator path. In particular,
-- the omitted company locale must reach the BEFORE trigger as null instead of
-- being pre-filled by a column default.
select set_config('o.english_created',atum.company_workspace_command_v11(
  current_setting('o.english_owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','English Company'))::text,true);
select set_config('o.english_company',current_setting('o.english_created')::jsonb#>>'{company,id}',true);
select is((select onboarding_locale from atum_private.company_workspaces
  where principal=current_setting('o.english_company')::uuid),'en',
  'an English-consent creator persists an English company locale');
select is((select display_name from atum_private.company_channels
  where company=current_setting('o.english_company')::uuid and onboarding_role='random'),'random',
  'an English-consent creator receives #random');
select results_eq($actual$
    select status,title from atum_private.company_board_cards
    where company=current_setting('o.english_company')::uuid order by status,title
  $actual$,$expected$
    values
      ('suggested'::text,'Example: a task the Chief of Staff picked up from a channel'::text),
      ('to_do'::text,'How to use this board'::text),
      ('to_do'::text,'How to use your company space'::text)
    order by 1,2
  $expected$,'an English-consent creator receives all English welcome/2 cards');

-- Readiness and publication reuse the current room, CoS membership and cloud
-- controller fences. Before those facts exist, work is honestly empty.
select set_config('o.controller',gen_random_uuid()::text,true);
insert into atum_private.cloud_controllers(id) values(current_setting('o.controller')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
  values(current_setting('o.controller')::uuid,repeat('c',64));
update atum_private.company_ai_identity_jobs set controller=current_setting('o.controller')::uuid
  where company=current_setting('o.company')::uuid;
select is(jsonb_array_length(atum.company_onboarding_welcome_work(
  current_setting('o.controller')::uuid,repeat('c',64),null)->'items'),0,
  'welcome work waits for actual room and agent readiness');

select set_config('o.agent',(select agent::text from atum_private.company_ai_identity_jobs
  where company=current_setting('o.company')::uuid),true);
select set_config('o.executor',(select executor::text from atum_private.company_ai_identity_jobs
  where company=current_setting('o.company')::uuid),true);
select set_config('o.bound',atum.company_ai_identity_bound(current_setting('o.controller')::uuid,repeat('c',64),
  current_setting('o.company')::uuid,current_setting('o.agent')::uuid,current_setting('o.executor')::uuid,
  current_setting('o.issuer'),'ONBOARDINGCOS','@chief-of-staff:onboarding-0368.invalid')::text,true);
update atum.matrix_executors set state='active',session_id='ONBOARDINGSESSION',
  expires_at=clock_timestamp()+interval '1 day' where id=current_setting('o.executor')::uuid;
update atum_private.cloud_enrollments set state='active',trust='trusted'
  where executor=current_setting('o.executor')::uuid;
insert into atum_private.company_ai_custody(
  executor,assignment_epoch,home_epoch,store_generation,generation,sealed_ciphertext)
values(current_setting('o.executor')::uuid,1,1,1,1,repeat('s',64));
update atum_private.company_ai_agents set state='ready'
  where company=current_setting('o.company')::uuid;
select set_config('o.general',(select id::text from atum_private.company_channels
  where company=current_setting('o.company')::uuid and system_key='default'),true);

select set_config('o.manager',atum.company_channel_manager_assign(current_setting('o.controller')::uuid,repeat('c',64),
  current_setting('o.issuer'),'ONBOARDINGMANAGER','@manager:onboarding-0368.invalid')::text,true);
update atum_private.company_channel_manager set session_state='active',session_id='ONBOARDINGMANAGERSESSION',
  session_expires=clock_timestamp()+interval '1 day',trust='active',lease_holder=gen_random_uuid(),
  lease_token=repeat('l',32),lease_generation=1,lease_acquired=clock_timestamp(),
  lease_expires=clock_timestamp()+interval '1 day' where singleton;
update atum_private.company_channels set state='active'
  where company=current_setting('o.company')::uuid and id=current_setting('o.general')::uuid;
update atum_private.company_channel_rooms room set create_attempted=true,
  room='!general:onboarding-0368.invalid',room_digest=repeat('1',64),policy_witness=repeat('2',64),
  reconciled_authority_generation=(select generation from atum_private.company_workspaces
    where principal=current_setting('o.company')::uuid),
  reconciled_channel_generation=(select generation from atum_private.company_channels
    where company=current_setting('o.company')::uuid and id=current_setting('o.general')::uuid),
  reconciled_manager_epoch=1,reconciled_channel_state='active',
  reconciled_members=array[current_setting('o.owner')::uuid],reconciled_exclusions='{}'::uuid[]
  where company=current_setting('o.company')::uuid and channel=current_setting('o.general')::uuid;
update atum_private.company_ai_channel_memberships set desired=true,room='!general:onboarding-0368.invalid',
  reconciled_scope_digest=repeat('3',64),policy_witness=repeat('2',64)
  where company=current_setting('o.company')::uuid and channel=current_setting('o.general')::uuid;
insert into atum_private.company_ai_service_observations(
  company,channel,principal,kind,user_id,membership,join_event,manager_assignment_epoch,
  combined_scope_digest,room,policy_witness)
values(current_setting('o.company')::uuid,current_setting('o.general')::uuid,current_setting('o.agent')::uuid,
  'company_cos','@chief-of-staff:onboarding-0368.invalid','join','$join:onboarding-0368.invalid',1,
  repeat('3',64),'!general:onboarding-0368.invalid',repeat('2',64));

select set_config('o.work',atum.company_onboarding_welcome_work(
  current_setting('o.controller')::uuid,repeat('c',64),null)::text,true);
select is(jsonb_array_length(current_setting('o.work')::jsonb->'items'),1,
  'one ready company yields one welcome work item');
select is(current_setting('o.work')::jsonb#>>'{items,0,roomId}','!general:onboarding-0368.invalid',
  'welcome targets the actual ready #general room');
select matches(current_setting('o.work')::jsonb#>>'{items,0,transactionId}','^atum-company-welcome-',
  'welcome work carries a stable Matrix transaction ID');
select set_config('o.intent',current_setting('o.work')::jsonb#>>'{items,0,intentId}',true);
select set_config('o.txn',current_setting('o.work')::jsonb#>>'{items,0,transactionId}',true);
select set_config('o.commit',atum.company_onboarding_welcome_commit(current_setting('o.controller')::uuid,
  repeat('c',64),jsonb_build_object('schemaVersion',1,'intentId',current_setting('o.intent'),
    'transactionId',current_setting('o.txn'),'roomId','!general:onboarding-0368.invalid',
    'eventId','$welcome:onboarding-0368.invalid'))::text,true);
select is(current_setting('o.commit')::jsonb->>'duplicate','false','first welcome commit publishes once');
select is((atum.company_onboarding_welcome_commit(current_setting('o.controller')::uuid,repeat('c',64),
  jsonb_build_object('schemaVersion',1,'intentId',current_setting('o.intent'),'transactionId',current_setting('o.txn'),
    'roomId','!general:onboarding-0368.invalid','eventId','$welcome:onboarding-0368.invalid'))->>'duplicate'),
  'true','lost commit response replays without welcome spam');
select is(jsonb_array_length(atum.company_onboarding_welcome_work(
  current_setting('o.controller')::uuid,repeat('c',64),null)->'items'),0,
  'published welcome leaves the work queue');

select * from finish();
rollback;
