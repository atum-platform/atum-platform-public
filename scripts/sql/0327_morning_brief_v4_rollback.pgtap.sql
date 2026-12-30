-- Run only after 0327_morning_brief_v4.down.sql. Proves rollback restores the
-- 0274 v3 generation rather than merely removing v4's named objects.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

select ok(to_regprocedure('atum_private.hoi_tham_instruction_v4(text)') is null
    and to_regprocedure('atum_private.morning_brief_v4_repair()') is null
    and to_regprocedure('atum_private.morning_brief_v4_write_guard()') is null,
  'rollback removes the v4 helper, repair and write guard');
select ok(to_regclass('atum_private.morning_brief_v4_repairs') is null,
  'rollback removes only the v4 repair proof table');
select has_function('atum_private','hoi_tham_instruction_v3',array['text'],'rollback retains the v3 instruction helper');
select has_function('atum_private','morning_brief_v3_write_guard',array[]::text[],'rollback restores the v3 write guard');
select ok(exists(select 1 from pg_trigger where tgrelid='atum_private.agent_routines'::regclass
      and tgname='morning_brief_v3_write_guard' and tgenabled='O')
    and not exists(select 1 from pg_trigger where tgrelid='atum_private.agent_routines'::regclass
      and tgname='morning_brief_v4_write_guard'),
  'rollback enables only the v3 routine guard');
select ok(position('hoi_tham_instruction_v3' in (select prosrc from pg_proc
      where oid='atum_private.ensure_default_routines(uuid)'::regprocedure))>0
    and position('hoi_tham_instruction_v4' in (select prosrc from pg_proc
      where oid='atum_private.ensure_default_routines(uuid)'::regprocedure))=0,
  'rollback restores v3 as the generation for new default routines');

insert into atum.principals(id,kind,state) values
  ('32790000-0000-4000-8000-000000000001','human','active'),
  ('32790000-0000-4000-8000-000000000002','agent','active'),
  ('32790000-0000-4000-8000-000000000003','human','active'),
  ('32790000-0000-4000-8000-000000000004','agent','active');
select is(atum.owner_time_zone_report('32790000-0000-4000-8000-000000000001','America/Los_Angeles'),true,
  'the rollback fixture accepts an English-locale zone');
select is(atum.owner_time_zone_report('32790000-0000-4000-8000-000000000003','Asia/Saigon'),true,
  'the rollback fixture accepts a Vietnamese-locale zone');
insert into atum.assistants(id,owner_principal,principal,identity_id,display_name,is_default,status) values
  ('32790000-0000-4000-8000-000000000011','32790000-0000-4000-8000-000000000001',
    '32790000-0000-4000-8000-000000000002',gen_random_uuid(),'Rollback English',true,'active'),
  ('32790000-0000-4000-8000-000000000012','32790000-0000-4000-8000-000000000003',
    '32790000-0000-4000-8000-000000000004',gen_random_uuid(),'Rollback Vietnamese',true,'active');
select ok((select title='Morning brief' and instruction=atum_private.hoi_tham_instruction_v3('en')
      and revision=1 from atum_private.agent_routines where agent='32790000-0000-4000-8000-000000000002')
    and (select title='Hỏi thăm' and instruction=atum_private.hoi_tham_instruction_v3('vi')
      and revision=1 from atum_private.agent_routines where agent='32790000-0000-4000-8000-000000000004')
    and atum_private.hoi_tham_instruction_v3('en')<>atum_private.hoi_tham_instruction_v3('vi'),
  'new accounts receive locale-specific v3 instructions and titles after rollback');

select * from finish();
rollback;
