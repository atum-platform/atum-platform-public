-- 0229 owner-editable assistant title and generated mark.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql

select set_config('p.assistant',(select id::text from atum.assistants
  where owner_principal=current_setting('f.owner')::uuid
    and principal=current_setting('f.agent')::uuid),true);

select has_column('atum','assistants','title','the canonical assistant owns its optional title');
select has_column('atum','assistants','mark_shape','the canonical assistant owns its mark shape');
select has_column('atum','assistants','mark_color','the canonical assistant owns its mark colour');
select has_function('atum','matrix_read_agent_presentation',array['uuid','uuid'],
  'the owner-native presentation read exists');
select has_function('atum','matrix_write_agent_presentation',array['uuid','uuid','bigint','text','text','text'],
  'the owner-native presentation write exists');
select ok(has_function_privilege('service_role','atum.matrix_read_agent_presentation(uuid,uuid)','EXECUTE')
    and has_function_privilege('service_role','atum.matrix_write_agent_presentation(uuid,uuid,bigint,text,text,text)','EXECUTE')
    and not has_function_privilege('authenticated','atum.matrix_read_agent_presentation(uuid,uuid)','EXECUTE'),
  'only service composition reaches owner presentation RPCs');
select ok(not has_function_privilege('service_role','atum_private.assistant_default_mark_shape(uuid)','EXECUTE')
    and not has_function_privilege('service_role','atum_private.assistant_default_mark_color(uuid)','EXECUTE'),
  'mark generation helpers remain private');
select ok((select prosecdef from pg_proc where oid=
    'atum_private.assistant_presentation_defaults()'::regprocedure),
  'the insert trigger can call private mark helpers without granting them to service composition');

select is((select title from atum.assistants where id=current_setting('p.assistant')::uuid),null::text,
  'existing assistants begin without an invented title');
select is((select mark_shape from atum.assistants where id=current_setting('p.assistant')::uuid),
  atum_private.assistant_default_mark_shape(current_setting('p.assistant')::uuid),
  'existing assistants receive the deterministic generated shape');
select is((select mark_color from atum.assistants where id=current_setting('p.assistant')::uuid),
  atum_private.assistant_default_mark_color(current_setting('p.assistant')::uuid),
  'existing assistants receive the deterministic generated colour');

create temporary table first_snapshot as select atum.matrix_read_agent_presentation(
  current_setting('f.owner')::uuid,current_setting('p.assistant')::uuid) r;
select is((select r->>'profile' from first_snapshot),'atum.agent-presentation/1',
  'the route returns the frozen presentation profile');
select is((select r->>'assistant_principal' from first_snapshot),current_setting('f.agent'),
  'the route binds the canonical assistant principal');
select ok((select r->'title'='null'::jsonb and r->'avatar_url'='null'::jsonb from first_snapshot),
  'absent title and photo remain explicit nulls');
select ok((select r->'mark'=jsonb_build_object(
    'shape',atum_private.assistant_default_mark_shape(current_setting('p.assistant')::uuid),
    'color',atum_private.assistant_default_mark_color(current_setting('p.assistant')::uuid)) from first_snapshot),
  'the generated fallback is a closed shape and colour');
select is((select r->'default_mark' from first_snapshot),(select r->'mark' from first_snapshot),
  'the provider publishes the server-derived reset target');

create temporary table written as select atum.matrix_write_agent_presentation(
  current_setting('f.owner')::uuid,current_setting('p.assistant')::uuid,
  (select (r->>'identity_revision')::bigint from first_snapshot),
  'Research partner','spark','violet') r;
select ok((select r->>'title'='Research partner' and r->'mark'='{"shape":"spark","color":"violet"}'::jsonb
    and (r->>'identity_revision')::bigint=(select (first_snapshot.r->>'identity_revision')::bigint+1 from first_snapshot)
    from written),'a title/mark write advances the shared identity revision once');
select is((select title||':'||mark_shape||':'||mark_color from atum.assistants
  where id=current_setting('p.assistant')::uuid),'Research partner:spark:violet',
  'the canonical assistant row holds presentation state');

select is(atum.matrix_write_agent_presentation(
  current_setting('f.owner')::uuid,current_setting('p.assistant')::uuid,
  (select (r->>'identity_revision')::bigint from first_snapshot),
  'Research partner','spark','violet'),(select r from written),
  'an exact lost-response retry replays without another revision');
select throws_ok(format($q$select atum.matrix_write_agent_presentation(%L::uuid,%L::uuid,%s,%L,%L,%L)$q$,
  current_setting('f.owner'),current_setting('p.assistant'),
  (select r->>'identity_revision' from first_snapshot),'Other','circle','blue'),
  'PT409','revision_conflict','a stale write cannot replace another device');

select is((atum.matrix_write_agent_presentation(
  current_setting('f.owner')::uuid,current_setting('p.assistant')::uuid,
  (select (r->>'identity_revision')::bigint from written),null,'heart','coral')->'title'),
  'null'::jsonb,'the owner can remove the optional title explicitly');

select throws_ok(format($q$select atum.matrix_write_agent_presentation(%L::uuid,%L::uuid,
  (select identity_revision from atum.assistants where id=%L::uuid),E'bad\nline','heart','coral')$q$,
  current_setting('f.owner'),current_setting('p.assistant'),current_setting('p.assistant')),
  'P0001','matrix_invalid','control characters never enter a title');
select throws_ok(format($q$select atum.matrix_write_agent_presentation(%L::uuid,%L::uuid,
  (select identity_revision from atum.assistants where id=%L::uuid),null,'blob','coral')$q$,
  current_setting('f.owner'),current_setting('p.assistant'),current_setting('p.assistant')),
  'P0001','matrix_invalid','unknown shapes fail closed');
select throws_ok(format($q$select atum.matrix_write_agent_presentation(%L::uuid,%L::uuid,
  (select identity_revision from atum.assistants where id=%L::uuid),null,'heart','#fff')$q$,
  current_setting('f.owner'),current_setting('p.assistant'),current_setting('p.assistant')),
  'P0001','matrix_invalid','arbitrary colour values fail closed');

select set_config('p.other_owner',atum.matrix_resolve_principal('https://authority.test/',
  '01JDRVCMPNXQ7R8S9T0V2W3X4Z')->>'principal',true);
select throws_ok(format($q$select atum.matrix_read_agent_presentation(%L::uuid,%L::uuid)$q$,
  current_setting('p.other_owner'),current_setting('p.assistant')),
  'P0001','matrix_not_found','another owner cannot read the presentation');

create temporary table generated_agent_begin as select atum.matrix_agent_create_begin(
  current_setting('f.owner')::uuid,'22700000-0000-4000-8000-000000000001','Generated') r;
create temporary table generated_agent_finish as select atum.matrix_agent_create_finish(
  current_setting('f.owner')::uuid,'22700000-0000-4000-8000-000000000001',
  'https://authority.test/','presentation-generated','@'||(r->>'username')||':authority.test') r
  from generated_agent_begin;
select ok((select a.title is null and a.mark_shape=atum_private.assistant_default_mark_shape(a.id)
    and a.mark_color=atum_private.assistant_default_mark_color(a.id)
    from atum.assistants a where a.principal=(select (r->'agent'->>'principal')::uuid from generated_agent_finish)),
  'new assistants receive server-generated marks without a client field');

select * from finish();
rollback;
