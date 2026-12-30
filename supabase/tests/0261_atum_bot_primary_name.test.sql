-- 0261: Atum Bot is the new primary placeholder, accepted only for a primary assistant.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(24);

-- The server validators and direct-write constraints all use the v6 wrapper.
select has_function('atum_private','assistant_name_reserved',array['text','boolean'],'the v6 reserved-name validator exists');
select has_function('atum_private','assistant_name_reserved_v5',array['text','boolean'],'the generated v5 validator is retained behind it');
select ok(has_function_privilege('service_role','atum_private.assistant_name_reserved(text,boolean)','EXECUTE')
    and has_function_privilege('service_role','atum_private.assistant_name_reserved_v5(text,boolean)','EXECUTE'),
  'the service role can evaluate the wrapper and its retained rule set');
select ok(not has_function_privilege('anon','atum_private.assistant_name_reserved(text,boolean)','EXECUTE')
    and not has_function_privilege('authenticated','atum_private.assistant_name_reserved(text,boolean)','EXECUTE'),
  'clients cannot call the private validator');
select ok((select convalidated and pg_get_constraintdef(oid) like '%assistant_name_reserved(display_name, is_default)%'
  from pg_constraint where conname='assistants_display_name_valid' and conrelid='atum.assistants'::regclass),
  'the validated assistant constraint uses the v6 validator');
select ok((select convalidated and pg_get_constraintdef(oid) like '%assistant_name_reserved(assistant_name, true)%'
  from pg_constraint where conname='handles_assistant_name_valid' and conrelid='atum.handles'::regclass),
  'the validated legacy projection uses the same primary policy');

select is(atum_private.assistant_name_reserved('Atum Bot',true),false,'Atum Bot is not reserved for the primary');
select is(atum_private.assistant_name_accept('  Atum   Bot  ',true),'Atum Bot','the primary validator stores the normalized placeholder');
select is(atum.assistant_name_check('Atum Bot',true),'{"name": "Atum Bot"}'::jsonb,
  'the Shell naming validator accepts Atum Bot for the primary');
select is(atum_private.assistant_name_accept('Atum-Bot',true),'Atum-Bot',
  'the primary exception mirrors Atum by assistant-name key');
select is(atum_private.assistant_name_reserved('Atum Bot',false),true,'Atum Bot remains reserved for non-primary assistants');
select throws_ok($$select atum.assistant_name_check('Atum Bot',false)$$,'22023','assistant_name_reserved',
  'the public validator refuses Atum Bot for a non-primary assistant');
select is(atum_private.assistant_name_accept('Atum',true),'Atum','the existing primary-only Atum name remains accepted');
select throws_ok($$select atum_private.assistant_name_accept('Atum Bot Official',true)$$,'22023','assistant_name_reserved',
  'a longer first-party-looking name is still reserved for the primary');
select throws_ok($$select atum_private.assistant_name_accept('Moon',true)$$,'22023','assistant_name_reserved',
  'the new exception does not relax another reserved name');

-- First sign-in provisions the Matrix agent, whose trigger owns the default name.
select set_config('b.owner',atum.matrix_resolve_principal('https://atum-bot-0261.example','owner')->>'principal',true);
set local role service_role;
select atum.matrix_assign_agent(current_setting('b.owner')::uuid,'https://atum-bot-0261.example',
  'mas-atum-bot-owner','@owner:atum-bot-0261.example');
select is((select display_name from atum.assistants
    where owner_principal=current_setting('b.owner')::uuid and is_default),'Atom',
  'a newly provisioned account gets Atom as its primary display name');
select throws_ok($$select atum.matrix_agent_create_begin(current_setting('b.owner')::uuid,
  '02610000-0000-4000-8000-000000000001','Atum Bot')$$,'22023','assistant_name_reserved',
  'the secondary-agent creation path refuses Atum Bot');
reset role;
select is(atum_private.assistant_name_reserved_v5('Atum Bot',true),true,
  'the primary exception is isolated to the v6 wrapper over the retained rule set');

-- Existing identities are never renamed when another account is provisioned.
insert into auth.users(id,email) values('02610000-0000-4000-8000-000000000021','existing-0261@example.test');
insert into atum.handles(user_id,handle,display_name,assistant_name,assistant_naming_state)
  values('02610000-0000-4000-8000-000000000021','existing-0261','Existing','Mai','done');
insert into atum.assistants(id,owner_user_id,identity_id,display_name,is_default)
  values('02610000-0000-4000-8000-000000000022','02610000-0000-4000-8000-000000000021',
    '02610000-0000-4000-8000-000000000023','Mai',true);
select is((select display_name from atum.assistants where id='02610000-0000-4000-8000-000000000022'),'Mai',
  'an existing primary keeps its chosen name');
select is((select assistant_name from atum.handles where user_id='02610000-0000-4000-8000-000000000021'),'Mai',
  'the existing legacy projection is untouched too');

-- If the legacy registration path sees the new product placeholder, it must not fabricate a
-- completed naming answer.
insert into auth.users(id,email) values('02610000-0000-4000-8000-000000000031','placeholder-0261@example.test');
insert into atum.handles(user_id,handle,display_name,assistant_name,assistant_naming_state)
  values('02610000-0000-4000-8000-000000000031','placeholder-0261','Placeholder',null,'unprompted');
insert into atum.assistants(id,owner_user_id,identity_id,display_name,is_default)
  values('02610000-0000-4000-8000-000000000032','02610000-0000-4000-8000-000000000031',
    '02610000-0000-4000-8000-000000000033','Atum Bot',true);
select is((select assistant_name from atum.handles where user_id='02610000-0000-4000-8000-000000000031'),null::text,
  'registering the placeholder does not record an owner-chosen name');
select is((select assistant_naming_state from atum.handles where user_id='02610000-0000-4000-8000-000000000031'),'unprompted',
  'registering the placeholder does not complete onboarding');
select lives_ok($$update atum.assistants set display_name='Atum Bot'
  where id='02610000-0000-4000-8000-000000000032'$$,
  'the direct primary constraint accepts Atum Bot');
select throws_ok($$insert into atum.assistants(id,owner_user_id,identity_id,display_name,is_default)
  values('02610000-0000-4000-8000-000000000034','02610000-0000-4000-8000-000000000031',
    '02610000-0000-4000-8000-000000000035','Atum Bot',false)$$,'23514',null,
  'the direct non-primary constraint refuses Atum Bot');

select * from finish();
rollback;
