-- 0273 seeds an active Main directly from assistant lifecycle and gives only
-- future seeds the bounded v2 morning-brief instruction.
begin;
-- Exercise the morning-brief contract independently of later default templates.
update atum_private.agent_routine_seed_settings set enabled=false where seed_key='weekly_roundup';
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

-- Prompt generation a NEW seed receives: the highest installed generation, without pinning
-- this lineage test to the version that happened to be current when the test was written.
create function pg_temp.seed_prompt(p_locale text) returns text language plpgsql as $$
declare v_name name; v_prompt text;
begin
  select p.proname into v_name from pg_proc p join pg_namespace n on n.oid=p.pronamespace
    where n.nspname='atum_private' and p.proname~'^hoi_tham_instruction_v[0-9]+$'
      and p.pronargs=1 and p.proargtypes='25'::oidvector
    order by substring(p.proname from '_v([0-9]+)$')::integer desc limit 1;
  if v_name is null then v_name:='hoi_tham_instruction'; end if;
  execute format('select atum_private.%I($1)',v_name) into v_prompt using p_locale;
  return v_prompt;
end $$;

select has_function('atum_private','hoi_tham_instruction_v2',array['text'],'the v2 seed instruction helper exists');
select has_function('atum_private','morning_brief_zone_reconcile',array['uuid','text'],'the bounded zone reconciliation helper exists');
select has_function('atum_private','agent_routine_seed_on_owner_time_zone',array[]::text[],'the owner-zone trigger helper exists');
select has_function('atum_private','agent_routine_seed_on_assistant',array[]::text[],'the assistant lifecycle trigger helper exists');
select ok(exists(select 1 from pg_trigger where tgname='agent_routine_seed_after_assistant'
    and tgrelid='atum.assistants'::regclass and not tgisinternal),
  'the assistant lifecycle trigger is installed');
select ok(exists(select 1 from pg_trigger where tgname='agent_routine_seed_after_owner_time_zone'
    and tgrelid='atum_private.owner_time_zones'::regclass and not tgisinternal),
  'the owner-zone retry trigger is installed');
select ok(not has_function_privilege('service_role','atum_private.hoi_tham_instruction_v2(text)','EXECUTE')
    and not has_function_privilege('authenticated','atum_private.hoi_tham_instruction_v2(text)','EXECUTE')
    and not has_function_privilege('service_role','atum_private.morning_brief_zone_reconcile(uuid,text)','EXECUTE')
    and not has_function_privilege('service_role','atum_private.agent_routine_seed_on_owner_time_zone()','EXECUTE')
    and not has_function_privilege('service_role','atum_private.agent_routine_seed_on_assistant()','EXECUTE')
    and not has_function_privilege('service_role','atum_private.ensure_default_routines(uuid)','EXECUTE'),
  'the prompt and seeding helpers remain private');

-- Prompt behavior, not a full-text snapshot.
select ok(atum_private.hoi_tham_instruction_v2('vi') like '[Bản tin sáng · nguồn hiện tại]%'
    and atum_private.hoi_tham_instruction_v2('en') like '[Morning brief · current sources]%'
    and atum_private.hoi_tham_instruction_v2('vi')<>atum_private.hoi_tham_instruction_v2('en')
    and atum_private.hoi_tham_instruction_v2('de')=atum_private.hoi_tham_instruction_v2('en'),
  'v2 has distinct Vietnamese and English instructions and an English fallback');
select ok((select bool_and(i=btrim(i) and char_length(i) between 1 and 20000
      and octet_length(i)<=65536 and i !~ '[\x00\x0B\x0C\x7F]')
    from (values(atum_private.hoi_tham_instruction_v2('vi')),
      (atum_private.hoi_tham_instruction_v2('en'))) v(i)),
  'both v2 prompts satisfy the routine instruction constraint');
select ok((select bool_and(i like '%"action":"status"%'
      and i like '%"action":"agenda","when":"today"%'
      and i like '%"action":"search_mail"%'
      and i like '%"action":"read_thread","sourceId"%"threadId"%'
      and i like '%"action":"search_drive","query"%'
      and i like '%"action":"read_file","sourceId"%"fileId"%'
      and i like '%at most 3%')
    from (values(atum_private.hoi_tham_instruction_v2('en'))) v(i)),
  'the English prompt uses the exact Google read contracts and mail bound');
select ok(atum_private.hoi_tham_instruction_v2('vi') like '%tối đa 3 luồng%tối đa 2 tệp%'
    and atum_private.hoi_tham_instruction_v2('en') like '%at most 3 threads%at most 2 apparently relevant files%',
  'both locales bound mail reads to three threads and Drive reads to two files');
select ok((select bool_and(i like '%"op":"list","unreadOnly":true,"sinceMs":CUTOFF,"limit":40%'
      and i like '%"op":"read","id"%"limit":5%'
      and i like '%86,400,000%' and i not like '%"sinceMs":86400000%'
      and i like '%encrypted=true%' and i like '%text=null%'
      and i like '%notifications%' and i like '%lastAt%')
    from (values(atum_private.hoi_tham_instruction_v2('vi')),
      (atum_private.hoi_tham_instruction_v2('en'))) v(i)),
  'both locales use list-40/read-5 chat bounds and an absolute previous-24h cutoff');
select ok((select bool_and((length(i)-length(replace(i,'session_search','')))/length('session_search')=1
      and i like '%"limit":3,"sort":"newest"%'
      and i like '%histor%'
      and i not like '%"around_message_id"%')
    from (values(atum_private.hoi_tham_instruction_v2('en'))) v(i)),
  'the English prompt makes one bounded history discovery and no scroll');
select ok(atum_private.hoi_tham_instruction_v2('vi') like '%đầu mối lịch sử cần kiểm tra%'
    and atum_private.hoi_tham_instruction_v2('vi') like '%không phải sổ việc bền vững%'
    and atum_private.hoi_tham_instruction_v2('en') like '%historical lead to verify%'
    and atum_private.hoi_tham_instruction_v2('en') like '%not a durable task ledger%',
  'historical leads are not presented as current or as a durable task ledger');
select ok(atum_private.hoi_tham_instruction_v2('vi') like '%Chưa kiểm tra được:%không chép mã lỗi kỹ thuật%'
    and atum_private.hoi_tham_instruction_v2('en') like '%Could not check:%not raw technical errors%',
  'coverage gaps are human-readable and never collapsed into an empty source');
select ok(atum_private.hoi_tham_instruction_v2('vi') like '%chủ hiện tại%không dùng lại sourceId%đã thu hồi%không phải nguồn trống%'
    and atum_private.hoi_tham_instruction_v2('en') like '%current owner%never reuse one from another account, owner, session or old result%'
    and atum_private.hoi_tham_instruction_v2('en') like '%unconnected, revoked, unavailable or partial status%not an empty source%',
  'Google reads stay on this owner and distinguish unconnected, revoked, unavailable and partial coverage');
select ok((select bool_and(i not like '%"action":"send_email"%'
      and i not like '%"action":"create_event"%'
      and i not like '%"action":"update_event"%'
      and i not like '%"op":"send"%'
      and i not ilike '%atum_recall%' and i not ilike '%gbrain%' and i not like '%send_message%')
    from (values(atum_private.hoi_tham_instruction_v2('vi')),
      (atum_private.hoi_tham_instruction_v2('en'))) v(i)),
  'the prompt names no send, write or memory-recall action');
select ok((select provolatile='i' from pg_proc where oid='atum_private.hoi_tham_instruction_v2(text)'::regprocedure),
  'the v2 source instructions stay static for every occurrence');
select isnt(atum_private.hoi_tham_instruction_v2('vi'),atum_private.hoi_tham_instruction('vi'),
  '0253 remains available while v2 is a separate future-seed helper');

-- Synthetic principals need no Matrix executor, cloud enrollment or inventory.
insert into atum.principals(id,kind,state) values
  ('27300000-0000-4000-8000-000000000001','human','active'),
  ('27300000-0000-4000-8000-000000000101','agent','active'),
  ('27300000-0000-4000-8000-000000000002','human','active'),
  ('27300000-0000-4000-8000-000000000102','agent','active'),
  ('27300000-0000-4000-8000-000000000003','human','active'),
  ('27300000-0000-4000-8000-000000000103','agent','active'),
  ('27300000-0000-4000-8000-000000000004','human','active'),
  ('27300000-0000-4000-8000-000000000104','agent','active'),
  ('27300000-0000-4000-8000-000000000005','human','active'),
  ('27300000-0000-4000-8000-000000000105','agent','active'),
  ('27300000-0000-4000-8000-000000000106','agent','active'),
  ('27300000-0000-4000-8000-000000000006','human','active'),
  ('27300000-0000-4000-8000-000000000107','agent','active');

-- Production ordering: /assistant persists a validated zone before Main creation.
select is((select count(*) from atum_private.owner_time_zones
    where owner='27300000-0000-4000-8000-000000000001'),0::bigint,
  'the fresh LA owner starts without a stored zone');
select is(atum.owner_time_zone_report('27300000-0000-4000-8000-000000000001','America/Los_Angeles'),true,
  'the existing report contract accepts LA before Main creation');
insert into atum.assistants(id,owner_principal,principal,identity_id,display_name,is_default,status) values
  ('27300000-0000-4000-8000-000000000201','27300000-0000-4000-8000-000000000001',
    '27300000-0000-4000-8000-000000000101',gen_random_uuid(),'Primary One',true,'active');
select ok(not exists(select 1 from atum_private.cloud_enrollments where agent='27300000-0000-4000-8000-000000000101')
    and not exists(select 1 from atum_private.agent_routine_inventory where agent='27300000-0000-4000-8000-000000000101')
    and (select count(*) from atum_private.agent_routines where agent='27300000-0000-4000-8000-000000000101')=1
    and (select count(*) from atum_private.agent_routine_seeds where agent='27300000-0000-4000-8000-000000000101')=1,
  'an inserted active Main seeds once without cloud enrollment or inventory');
select is((select instruction from atum_private.agent_routines where agent='27300000-0000-4000-8000-000000000101'),
  pg_temp.seed_prompt('en'),'a fresh LA Main receives the English seed prompt of the installed generation');
select ok((select timezone='America/Los_Angeles'
      and schedule='{"kind":"daily","hour":8,"minute":0}'::jsonb
    from atum_private.agent_routines where agent='27300000-0000-4000-8000-000000000101'),
  'the fresh LA brief is scheduled at local 08:00');

update atum.assistants set status='active' where id='27300000-0000-4000-8000-000000000201';
select ok((select count(*) from atum_private.agent_routines where agent='27300000-0000-4000-8000-000000000101')=1
    and (select count(*) from atum_private.agent_routine_seeds where agent='27300000-0000-4000-8000-000000000101')=1,
  'a repeated qualifying update is idempotent');

insert into atum.assistants(id,owner_principal,principal,identity_id,display_name,is_default,status) values
  ('27300000-0000-4000-8000-000000000202','27300000-0000-4000-8000-000000000002',
    '27300000-0000-4000-8000-000000000102',gen_random_uuid(),'Secondary Two',false,'active');
update atum.assistants set status='active' where id='27300000-0000-4000-8000-000000000202';
select ok(not exists(select 1 from atum_private.agent_routine_seeds where agent='27300000-0000-4000-8000-000000000102'),
  'a non-Main insert and update do not seed');
update atum.assistants set is_default=true where id='27300000-0000-4000-8000-000000000202';
select ok(not exists(select 1 from atum_private.agent_routines where agent='27300000-0000-4000-8000-000000000102')
    and not exists(select 1 from atum_private.agent_routine_seeds where agent='27300000-0000-4000-8000-000000000102'),
  'promotion with no stored zone defers without consuming the receipt');
select is(atum.owner_time_zone_report('27300000-0000-4000-8000-000000000002','America/Los_Angeles'),true,
  'a later accepted roster-zone report retries the deferred seed');
select ok((select count(*) from atum_private.agent_routines where agent='27300000-0000-4000-8000-000000000102')=1
    and (select count(*) from atum_private.agent_routine_seeds where agent='27300000-0000-4000-8000-000000000102')=1,
  'the later zone report seeds exactly once');

-- The default remains owner-editable, exactly one per owner, and a disabled
-- owner-edited seed is not overwritten by a later qualifying lifecycle update.
update atum_private.agent_routines set instruction='Owner edited brief.',enabled=false,revision=revision+1
  where agent='27300000-0000-4000-8000-000000000102';
update atum.assistants set display_name='Edited Primary Two',status='active'
  where id='27300000-0000-4000-8000-000000000202';
select ok((select display_name from atum.assistants where id='27300000-0000-4000-8000-000000000202')='Edited Primary Two'
    and (select instruction='Owner edited brief.' and not enabled from atum_private.agent_routines
      where agent='27300000-0000-4000-8000-000000000102')
    and (select count(*) from atum_private.agent_routines where agent='27300000-0000-4000-8000-000000000102')=1,
  'an owner edit and disable survive the assistant trigger without a duplicate');
select is(atum.owner_time_zone_report('27300000-0000-4000-8000-000000000002','Europe/Berlin'),true,
  'a later owner-zone change is accepted');
select ok((select instruction='Owner edited brief.' and not enabled and timezone='America/Los_Angeles'
    from atum_private.agent_routines where agent='27300000-0000-4000-8000-000000000102'),
  'legacy reconciliation preserves an owner-edited and disabled seed');
create function pg_temp.second_default_refused() returns boolean language plpgsql as $$
begin
  insert into atum.assistants(id,owner_principal,principal,identity_id,display_name,is_default,status) values
    ('27300000-0000-4000-8000-000000000206','27300000-0000-4000-8000-000000000002',
      '27300000-0000-4000-8000-000000000106',gen_random_uuid(),'Another Primary',true,'active');
  return false;
exception when unique_violation then return true;
end $$;
select ok(pg_temp.second_default_refused()
    and (select count(*) from atum.assistants
      where owner_principal='27300000-0000-4000-8000-000000000002' and is_default)=1,
  'the existing authority still permits exactly one editable default per owner');

insert into atum_private.agent_routine_seed_settings(seed_key,agent,enabled)
  values('hoi_tham','27300000-0000-4000-8000-000000000103',false);
insert into atum_private.owner_time_zones(owner,zone)
  values('27300000-0000-4000-8000-000000000003','America/Los_Angeles');
insert into atum.assistants(id,owner_principal,principal,identity_id,display_name,is_default,status) values
  ('27300000-0000-4000-8000-000000000203','27300000-0000-4000-8000-000000000003',
    '27300000-0000-4000-8000-000000000103',gen_random_uuid(),'Primary Three',true,'active');
update atum.assistants set status='active' where id='27300000-0000-4000-8000-000000000203';
select ok(not exists(select 1 from atum_private.agent_routine_seeds where agent='27300000-0000-4000-8000-000000000103')
    and not exists(select 1 from atum_private.agent_routines where agent='27300000-0000-4000-8000-000000000103'),
  'a per-agent false override beats insert and repeat-update seeding');

-- Promotion adopts an owner-written row byte-for-byte rather than replacing it.
insert into atum.assistants(id,owner_principal,principal,identity_id,display_name,is_default,status) values
  ('27300000-0000-4000-8000-000000000204','27300000-0000-4000-8000-000000000004',
    '27300000-0000-4000-8000-000000000104',gen_random_uuid(),'Secondary Four',false,'active');
insert into atum_private.agent_routines(id,owner,assistant,agent,title,instruction,schedule,timezone,
  enabled,notifications,next_run_at) values(
  '27300000-0000-4000-8000-000000000304','27300000-0000-4000-8000-000000000004',
  '27300000-0000-4000-8000-000000000204','27300000-0000-4000-8000-000000000104',
  'Morning brief','Owner custom brief.','{"kind":"daily","hour":7,"minute":30}','UTC',true,false,
  clock_timestamp()+interval '1 day');
update atum.assistants set is_default=true where id='27300000-0000-4000-8000-000000000204';
select ok((select routine from atum_private.agent_routine_seeds
      where agent='27300000-0000-4000-8000-000000000104' and seed_key='hoi_tham')
      ='27300000-0000-4000-8000-000000000304',
  'an owner-authored custom row can be adopted without inventing a seed timezone');
select is(atum.owner_time_zone_report('27300000-0000-4000-8000-000000000004','UTC'),true,
  'a later valid zone is accepted without rewriting the adopted custom row');
select ok((select routine from atum_private.agent_routine_seeds
      where agent='27300000-0000-4000-8000-000000000104' and seed_key='hoi_tham')
      ='27300000-0000-4000-8000-000000000304'
    and (select instruction from atum_private.agent_routines where id='27300000-0000-4000-8000-000000000304')='Owner custom brief.'
    and (select count(*) from atum_private.agent_routines where agent='27300000-0000-4000-8000-000000000104')=1,
  'promotion adopts an existing custom row without rewriting or duplicating it');

-- Deletion leaves the receipt tombstone, and a later lifecycle update cannot resurrect the job.
delete from atum_private.agent_routines where agent='27300000-0000-4000-8000-000000000101';
update atum.assistants set is_default=true where id='27300000-0000-4000-8000-000000000201';
select is(atum.owner_time_zone_report('27300000-0000-4000-8000-000000000001','America/New_York'),true,
  'a later zone report reaches the deleted-seed tombstone');
select ok(not exists(select 1 from atum_private.agent_routines where agent='27300000-0000-4000-8000-000000000101')
    and (select count(*) from atum_private.agent_routine_seeds where agent='27300000-0000-4000-8000-000000000101')=1,
  'deleting a seeded job leaves its receipt and assistant/zone triggers do not resurrect it');

-- Make one pre-existing active Main eligible but missing, then exercise the existing bounded backfill.
insert into atum_private.agent_routine_seed_settings(seed_key,agent,enabled)
  values('hoi_tham','27300000-0000-4000-8000-000000000105',false);
insert into atum_private.owner_time_zones(owner,zone)
  values('27300000-0000-4000-8000-000000000005','America/Los_Angeles');
insert into atum.assistants(id,owner_principal,principal,identity_id,display_name,is_default,status) values
  ('27300000-0000-4000-8000-000000000205','27300000-0000-4000-8000-000000000005',
    '27300000-0000-4000-8000-000000000105',gen_random_uuid(),'Primary Five',true,'active');
delete from atum_private.agent_routine_seed_settings
  where seed_key='hoi_tham' and agent='27300000-0000-4000-8000-000000000105';
select is(atum_private.agent_routine_seed_backfill(200),1,'the migration-sized bounded backfill seeds one existing eligible missing Main');
select is(atum_private.agent_routine_seed_backfill(200),0,'the existing backfill remains idempotent');
select is((select instruction from atum_private.agent_routines where agent='27300000-0000-4000-8000-000000000105'),
  pg_temp.seed_prompt('en'),'the corrected ensure path gives a backfilled row the owner-zone locale');
select is((select timezone from atum_private.agent_routines where agent='27300000-0000-4000-8000-000000000105'),
  'America/Los_Angeles','an existing eligible Main keeps 08:00 in the recorded owner time zone');

-- A legacy exact fallback is corrected once when a real zone arrives. Unknown
-- zones do nothing, while edits/disables and deleted receipt tombstones do not match.
insert into atum.assistants(id,owner_principal,principal,identity_id,display_name,is_default,status) values
  ('27300000-0000-4000-8000-000000000207','27300000-0000-4000-8000-000000000006',
    '27300000-0000-4000-8000-000000000107',gen_random_uuid(),'Legacy Primary',true,'active');
select ok(not exists(select 1 from atum_private.agent_routines where agent='27300000-0000-4000-8000-000000000107'),
  'a missing zone creates neither a fallback routine nor a receipt');
insert into atum_private.agent_routines(id,owner,assistant,agent,title,instruction,schedule,timezone,
  enabled,notifications,next_run_at) values(
  '27300000-0000-4000-8000-000000000307','27300000-0000-4000-8000-000000000006',
  '27300000-0000-4000-8000-000000000207','27300000-0000-4000-8000-000000000107',
  'Hỏi thăm',atum_private.hoi_tham_instruction_v2('vi'),'{"kind":"daily","hour":8,"minute":0}',
  'Asia/Ho_Chi_Minh',true,true,clock_timestamp()+interval '1 day');
insert into atum_private.agent_routine_seeds(agent,seed_key,routine) values(
  '27300000-0000-4000-8000-000000000107','hoi_tham','27300000-0000-4000-8000-000000000307');
select is(atum.owner_time_zone_report('27300000-0000-4000-8000-000000000006','Mars/Olympus'),false,
  'an unknown zone is refused');
select is((select timezone from atum_private.agent_routines where id='27300000-0000-4000-8000-000000000307'),
  'Asia/Ho_Chi_Minh','an unknown zone does not rewrite or cement another fallback');
select is(atum.owner_time_zone_report('27300000-0000-4000-8000-000000000006','America/Los_Angeles'),true,
  'a later valid zone is accepted');
select ok((select timezone='America/Los_Angeles' and title='Morning brief'
      and instruction=pg_temp.seed_prompt('en') and revision=2
      and schedule='{"kind":"daily","hour":8,"minute":0}'::jsonb
    from atum_private.agent_routines where id='27300000-0000-4000-8000-000000000307')
    and (select count(*) from atum_private.agent_routine_seeds
      where agent='27300000-0000-4000-8000-000000000107')=1,
  'the accepted zone reconciles one untouched legacy fallback to local 08:00 without replacing its receipt');
select ok(not exists(select 1 from atum_private.agent_routines r
    join atum.assistants a on a.id=r.assistant
    where r.owner<>a.owner_principal or r.agent<>a.principal),
  'every seeded or adopted routine remains isolated to its assistant owner and principal');

select * from finish();
rollback;
