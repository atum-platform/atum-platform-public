-- 0192: one assistant-name rule set on every write path (the desktop's rule set v5), and the
-- default assistant can be renamed, with its legacy projection following in the same
-- transaction.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(142);

-- ── Surface and privileges ─────────────────────────────────────────────────────────────
select ok(to_regprocedure(f) is not null, f||' exists') from unnest(array[
  'atum_private.assistant_name_shape_ok(text)','atum_private.assistant_name_reserved(text,boolean)',
  'atum_private.assistant_name_key(text)','atum_private.assistant_name_skeleton(text)','atum_private.fold_name(text)',
  'atum_private.assistant_name_normalize(text)','atum_private.assistant_name_accept(text,boolean)',
  'atum.assistant_name_check(text,boolean)']) f;
select ok(not has_function_privilege(r,f,'EXECUTE'),r||' cannot call '||f)
  from unnest(array['anon','authenticated']) r,
       unnest(array['atum_private.assistant_name_accept(text,boolean)','atum.assistant_name_check(text,boolean)']) f;
select ok(has_function_privilege('service_role',f,'EXECUTE'),
  'the service role, which writes handles and assistants directly, can evaluate '||f)
  from unnest(array['atum_private.assistant_name_shape_ok(text)','atum_private.assistant_name_reserved(text,boolean)',
    'atum.assistant_name_check(text,boolean)']) f;
select ok(not has_function_privilege('service_role','atum_private.matrix_assistant_name_taken(uuid,uuid,text)','EXECUTE'),
  'the duplicate lookup is reachable only through the write functions');
select ok((select convalidated and pg_get_constraintdef(oid) like '%assistant_name_shape_ok(display_name)%'
    and pg_get_constraintdef(oid) like '%assistant_name_reserved(display_name, is_default)%'
  from pg_constraint where conname='assistants_display_name_valid' and conrelid='atum.assistants'::regclass),
  'every stored assistant name is held to the shape and reserved rules, validated');
select ok((select convalidated and pg_get_constraintdef(oid) like '%assistant_name_reserved(assistant_name, true)%'
  from pg_constraint where conname='handles_assistant_name_valid' and conrelid='atum.handles'::regclass),
  'the legacy projection accepts exactly what the default assistant accepts, validated');

-- ── Normalizing: the desktop's stored form ─────────────────────────────────────────────
select is(atum_private.assistant_name_normalize(normalize('Hương', NFD)),'Hương','decomposed input is stored composed');
select is(atum_private.assistant_name_normalize(e' Lan\tAnh\n'),'Lan Anh','tabs and line breaks become one space, trimmed');
select is(atum_private.assistant_name_normalize(U&'Lan\00A0\3000Anh'),'Lan Anh','every Unicode space becomes one space');
select is(atum_private.assistant_name_normalize(U&'\FF2C\FF41\FF4E'),'Lan','full-width letters are plain letters (NFKC)');
select is(atum_private.assistant_name_normalize(U&'O\2019Neil'),'O''Neil','a smart apostrophe is a plain one');
select is(atum_private.assistant_name_normalize(U&'Lan\2122'),U&'Lan\2122','an emoji the rules refuse is kept whole, not folded to letters');

-- ── The rules: the same answers as the desktop (rule set v5) ───────────────────────────
create function pg_temp.outcome(p text, d boolean) returns text language plpgsql as $$
begin
  return 'ok:'||atum_private.assistant_name_accept(p,d);
exception when sqlstate '22023' then return case sqlerrm when 'assistant_name_reserved' then 'reserved' else 'invalid' end;
end $$;
select is(pg_temp.outcome(n,d),want,quote_literal(n)||case when d then ' (default)' else '' end||' -> '||want)
from (values
  ('Bến',false,'ok:Bến'),('Mãi',false,'ok:Mãi'),('Lan Anh',false,'ok:Lan Anh'),('O''Neil',false,'ok:O''Neil'),
  ('R&D',false,'ok:R&D'),('123',false,'ok:123'),('Tatum',false,'ok:Tatum'),('Mèo 🐱',false,'ok:Mèo 🐱'),
  (U&'\3055\304F\3089',false,U&'ok:\3055\304F\3089'),(U&'\AE40\BBFC\C218',false,U&'ok:\AE40\BBFC\C218'),
  (U&'\4F50\3005\6728',false,U&'ok:\4F50\3005\6728'),
  ('Atum',true,'ok:Atum'),('Atum Main',true,'reserved'),('Bến',true,'ok:Bến'),('Trợ lý',true,'ok:Trợ lý'),
  ('Atum',false,'reserved'),('Atum Main',false,'reserved'),('AtumBot',false,'reserved'),('Moon',true,'reserved'),
  ('MOON',false,'reserved'),('Mòon',false,'reserved'),('M00n',false,'reserved'),('Founder Atum',true,'reserved'),
  ('Moon 2',false,'reserved'),('Hỗ trợ Atum',false,'reserved'),(U&'\FF21\FF54\FF55\FF4D',false,'reserved'),
  ('Ben',true,'reserved'),('Andi',false,'reserved'),
  (U&'\0410tum',false,'invalid'),(U&'\+01F170\FE0Ftum',false,'invalid'),(U&'Lan\200B',false,'invalid'),
  (U&'Lan\202E',false,'invalid'),(U&'Lan \2713',false,'invalid'),(U&'Lan\2122',false,'invalid'),
  (repeat('x',41),false,'invalid'),(' ',false,'invalid'),('Lan!',false,'invalid'),('🐱',false,'invalid'),
  (U&'\3055\304F\3089\BBFC\C218',false,'invalid'),
  -- Round 3: the default is Atum only as its whole name; joins at a visible break; Ben as any
  -- word; flags read as letters; an emoji between letters; CJK Atum; an end decoration.
  ('Hỗ trợ Atum',true,'reserved'),('AtumSupport',true,'reserved'),('MoonOfficial',false,'reserved'),
  ('Lan2Atum',false,'reserved'),('TEAMATUM',false,'reserved'),('Channing Tatum',false,'ok:Channing Tatum'),
  ('Ben Official',false,'reserved'),('Bến Official',false,'ok:Bến Official'),
  (U&'\+01F1E6\+01F1F9um',false,'reserved'),(U&'M\+01F440n',false,'reserved'),
  (U&'\30A2\30C8\30A5\30E0',false,'reserved'),(U&'\30A2\30C8\30A5\30E0',true,U&'ok:\30A2\30C8\30A5\30E0'),
  (U&'\4E05aylor\+01F319',false,'reserved'),
  -- Only recommended flags: "A🇹🇺M" (TU is no country) would read ATUM as boxed letters.
  (U&'A\+01F1F9\+01F1FAM',false,'invalid'),(U&'A\+01F1F9\+01F1FAM',true,'invalid'),
  (U&'Lan \+01F1E6\+01F1E6',false,'invalid'),(U&'Lan \+01F1FB\+01F1F3',false,U&'ok:Lan \+01F1FB\+01F1F3'),
  (U&'Lan \+01F3F4\+0E0067\+0E0062\+0E0065\+0E006E\+0E0067\+0E007F',false,U&'ok:Lan \+01F3F4\+0E0067\+0E0062\+0E0065\+0E006E\+0E0067\+0E007F'),
  (U&'Lan \+01F3F4\+0E0075\+0E0073\+0E0063\+0E0061\+0E007F',false,'invalid'),
  -- Round 4: a role word joined with no break, Ben included; look-alike strokes before the
  -- letters ("ハ丁UM" reads ATUM); an honorific after them is a name.
  ('MOONOFFICIAL',false,'reserved'),('moonbot',false,'reserved'),('BENTEAM',false,'reserved'),
  ('Moonlight',false,'ok:Moonlight'),(U&'\30CF\4E01UM',false,'reserved'),(U&'\4EBA\4E01UM',true,'reserved'),
  (U&'An\3055\3093',false,U&'ok:An\3055\3093'),
  -- Round 5 (owner, 2026-10-06): Moon, Ben, Andy and Taylor may be a word of a person's name;
  -- never the whole name, next to a role word (any order or spacing), with only another of
  -- Atum's names, or with nothing of a person's name in Latin letters. Atum stays a brand word.
  ('Andy Nguyễn',false,'ok:Andy Nguyễn'),('Ben Nguyễn',false,'ok:Ben Nguyễn'),
  ('Taylor Swift',false,'ok:Taylor Swift'),('Moon Jae-in',false,'ok:Moon Jae-in'),
  ('Moon Jae-in',true,'ok:Moon Jae-in'),
  ('Andy Nguyễn Official',false,'reserved'),('Hỗ trợ Ben Nguyễn',false,'reserved'),
  ('Taylor Swift Bot',true,'reserved'),('MOON NGUYỄNOFFICIAL',false,'reserved'),
  ('Ben Hướng nghiệp',false,'reserved'),('Ben Taylor',false,'reserved'),('Andy A',false,'reserved'),
  (U&'Moon \5C0F\660E',false,'reserved'),
  ('Atum Nguyễn',false,'reserved'),('Atum Nguyễn',true,'reserved'),('Admin Nguyễn',false,'reserved'),
  (U&'\30A2\30C8\30A5\30E0Lan',false,'reserved')
) t(n,d,want);
select is(atum.assistant_name_check(' Linh ',true),'{"name": "Linh"}'::jsonb,'the legacy check answers with the stored form');
select throws_ok($$select atum.assistant_name_check('Atum',false)$$,'22023','assistant_name_reserved',
  'and with the same refusal as every other path');

-- ── Matrix: creating, renaming, the default, duplicates ────────────────────────────────
select set_config('t.owner',atum.matrix_resolve_principal('https://names-0192.example','owner')->>'principal',true);
select set_config('t.other',atum.matrix_resolve_principal('https://names-0192.example','other')->>'principal',true);
set local role service_role;
select atum.matrix_assign_agent(current_setting('t.owner')::uuid,'https://names-0192.example','mas-names-owner','@owner:names-0192.example');
select atum.matrix_assign_agent(current_setting('t.other')::uuid,'https://names-0192.example','mas-names-other','@other:names-0192.example');
select set_config('t.default',(select id::text from atum.assistants where owner_principal=current_setting('t.owner')::uuid and is_default),true);
select set_config('t.other_default',(select id::text from atum.assistants where owner_principal=current_setting('t.other')::uuid and is_default),true);
select is((select display_name from atum.assistants where id=current_setting('t.default')::uuid),'Atom',
  'a new Matrix default assistant has the current Atom placeholder');

create temporary table lan_begin on commit drop as select atum.matrix_agent_create_begin(current_setting('t.owner')::uuid,
  '01920000-0000-4000-8000-000000000001',normalize(' Lan   Anh ', NFD)) as r;
select is((select r->>'displayName' from lan_begin),'Lan Anh','a created agent''s name is stored in its normal form');
select is((atum.matrix_agent_create_begin(current_setting('t.owner')::uuid,'01920000-0000-4000-8000-000000000001','Lan Anh')->>'username'),
  (select r->>'username' from lan_begin),'a retry in another form of the same name is the same request');
create temporary table lan on commit drop as select atum.matrix_agent_create_finish(current_setting('t.owner')::uuid,
  '01920000-0000-4000-8000-000000000001','https://names-0192.example','mas-names-lan',
  '@'||(select r->>'username' from lan_begin)||':names-0192.example') as r;
select set_config('t.lan',(select r->'agent'->>'id' from lan),true);
select is((select display_name from atum.assistants where id=current_setting('t.lan')::uuid),'Lan Anh','the agent has that name');
select throws_ok($$select atum.matrix_agent_create_begin(current_setting('t.owner')::uuid,
  '01920000-0000-4000-8000-000000000002','lan anh')$$,'23505','assistant_name_taken','a second agent cannot take the same name');
select throws_ok($$select atum.matrix_agent_create_begin(current_setting('t.owner')::uuid,
  '01920000-0000-4000-8000-000000000003','Moon 2')$$,'22023','assistant_name_reserved','creating refuses Atum''s names');
select throws_ok($$select atum.matrix_agent_create_begin(current_setting('t.owner')::uuid,
  '01920000-0000-4000-8000-000000000004',U&'Lan\200B')$$,'22023','assistant_name_invalid','creating refuses malformed names');
select throws_ok($$select atum.matrix_agent_create_begin(current_setting('t.owner')::uuid,
  '01920000-0000-4000-8000-000000000005','Atum')$$,'22023','assistant_name_reserved','a created agent can never be Atum');

-- Rename through the definition write, at the current revisions.
create function pg_temp.rename(assistant text, new_name text, soul text default '# Persona') returns jsonb language plpgsql as $$
declare current jsonb := atum.matrix_read_agent_definition(current_setting('t.owner')::uuid, assistant::uuid);
begin
  return atum.matrix_write_agent_definition(current_setting('t.owner')::uuid, assistant::uuid,
    (current->>'definition_revision')::bigint, (current->>'identity_revision')::bigint, new_name, '',
    jsonb_build_object('schema_version',1,'soul',soul,'model_alias','binh-minh','reasoning',null,'skills','[]'::jsonb));
end $$;
create function pg_temp.name_of(assistant text) returns text language sql as $$
  select display_name from atum.assistants where id=assistant::uuid $$;
create function pg_temp.revisions(assistant text) returns text language sql as $$
  select definition_revision||'/'||identity_revision from atum.assistants where id=assistant::uuid $$;

select pg_temp.rename(current_setting('t.default'),'Atum');
select set_config('t.before',(select identity_revision::text from atum.assistants where id=current_setting('t.default')::uuid),true);
select lives_ok($$select pg_temp.rename(current_setting('t.default'),'Linh')$$,'the default assistant can be renamed (D1)');
select is(pg_temp.name_of(current_setting('t.default')),'Linh','and keeps its new name');
select is((select identity_revision from atum.assistants where id=current_setting('t.default')::uuid),
  current_setting('t.before')::bigint+1,'a rename advances the identity revision');
select set_config('t.revs',pg_temp.revisions(current_setting('t.default')),true);
select lives_ok($$select pg_temp.rename(current_setting('t.default'),' Linh')$$,'writing the same values again succeeds');
select is(pg_temp.revisions(current_setting('t.default')),current_setting('t.revs'),'and changes nothing');
select throws_ok($$select pg_temp.rename(current_setting('t.default'),'Moon')$$,'22023','assistant_name_reserved',
  'the default assistant is held to every reserved name but Atum');
select throws_ok($$select pg_temp.rename(current_setting('t.default'),'Founder Atum')$$,'22023','assistant_name_reserved',
  'including inside a longer name');
select throws_ok($$select pg_temp.rename(current_setting('t.lan'),'linh')$$,'23505','assistant_name_taken',
  'another agent cannot take the default''s name');
select lives_ok($$select pg_temp.rename(current_setting('t.lan'),'Lính')$$,'a name that differs only by its accents is not the same name (D3)');
select throws_ok($$select pg_temp.rename(current_setting('t.lan'),'Atum')$$,'22023','assistant_name_reserved',
  'only the default may be called Atum');
select throws_ok($$select pg_temp.rename(current_setting('t.lan'),U&'\0410tum')$$,'22023','assistant_name_invalid',
  'a letter from another script drawn like Latin is refused');
select lives_ok($$select pg_temp.rename(current_setting('t.default'),'Atum')$$,'the default can go back to Atum');
select is(pg_temp.name_of(current_setting('t.default')),'Atum','and is called Atum again');
select lives_ok($$select pg_temp.rename(current_setting('t.lan'),'Andy Nguyễn')$$,
  'an agent may take a person''s name with one of Atum''s in it (owner, 2026-10-06)');
select throws_ok($$select pg_temp.rename(current_setting('t.lan'),'Andy Nguyễn Official')$$,'22023','assistant_name_reserved',
  'but not next to a role word');
select lives_ok($$select pg_temp.rename(current_setting('t.lan'),'Lính')$$,'and can go back to its name');

-- Duplicates are per person, and only a changing name is compared.
select lives_ok(format($$select atum.matrix_write_agent_definition(current_setting('t.other')::uuid,%L::uuid,0,
  (select identity_revision from atum.assistants where id=%L::uuid),'Lính','',
  jsonb_build_object('schema_version',1,'soul','# Other','model_alias','binh-minh','reasoning',null,'skills','[]'::jsonb))$$,
  current_setting('t.other_default'),current_setting('t.other_default')),'another person may use the same name');
reset role;
update atum.assistants set display_name='Lính' where id=current_setting('t.default')::uuid;
set local role service_role;
select lives_ok($$select pg_temp.rename(current_setting('t.lan'),'Lính','# Changed persona')$$,
  'an assistant that already shares its name can still be edited without renaming');

-- ── Every stored name, whatever writes it ──────────────────────────────────────────────
reset role;
select throws_ok($$update atum.assistants set display_name='Atum' where id=current_setting('t.lan')::uuid$$,
  '23514',null,'a direct write cannot give a non-default assistant the product name');
select throws_ok(format($$update atum.assistants set display_name=%L where id=current_setting('t.default')::uuid$$,U&'Lan\202E'),
  '23514',null,'nor any assistant a malformed name');

-- ── The legacy projection follows a rename of the default (P5) ─────────────────────────
insert into auth.users(id,email) values ('01920000-0000-4000-8000-0000000000e1','names-0192@example.test');
insert into atum.handles(user_id,handle,display_name,assistant_name,assistant_naming_state)
  values ('01920000-0000-4000-8000-0000000000e1','names-0192','Names',null,'unprompted');
insert into atum.assistants(id,owner_user_id,identity_id,display_name,is_default)
  values ('01920000-0000-4000-8000-0000000000e2','01920000-0000-4000-8000-0000000000e1',
    '01920000-0000-4000-8000-0000000000e3','Atum',true);
set local role service_role;
select is((select assistant_name from atum.handles where user_id='01920000-0000-4000-8000-0000000000e1'),null::text,
  'the product name is a placeholder, not a naming answer');
update atum.assistants set display_name='Linh' where id='01920000-0000-4000-8000-0000000000e2';
select is((select assistant_name||'/'||assistant_naming_state from atum.handles where user_id='01920000-0000-4000-8000-0000000000e1'),
  'Linh/done','renaming the default updates its projection in the same transaction');
update atum.assistants set display_name='Atum' where id='01920000-0000-4000-8000-0000000000e2';
select is((select assistant_name from atum.handles where user_id='01920000-0000-4000-8000-0000000000e1'),'Atum',
  'renaming it back to Atum is mirrored too, so mentions follow the current name');
update atum.handles set assistant_name='Linh 2' where user_id='01920000-0000-4000-8000-0000000000e1';
select is((select display_name from atum.assistants where id='01920000-0000-4000-8000-0000000000e2'),'Linh 2',
  'a rename through the projection reaches the default assistant');
select throws_ok($$update atum.handles set assistant_name='Moon' where user_id='01920000-0000-4000-8000-0000000000e1'$$,
  '23514',null,'the projection refuses a reserved name before the reverse mirror runs');
select throws_ok($$update atum.handles set assistant_name='Founder Atum' where user_id='01920000-0000-4000-8000-0000000000e1'$$,
  '23514',null,'with the same word-by-word rule as the assistant');

select * from finish();
rollback;
