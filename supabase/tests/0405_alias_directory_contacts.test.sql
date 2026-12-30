begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select * from no_plan();

-- ── The boundary: service-only entry point, private budget ─────────────────────────────
select ok(has_function_privilege('service_role', 'atum.alias_directory_contacts(uuid,text[])', 'EXECUTE')
    and not has_function_privilege('anon', 'atum.alias_directory_contacts(uuid,text[])', 'EXECUTE')
    and not has_function_privilege('authenticated', 'atum.alias_directory_contacts(uuid,text[])', 'EXECUTE')
    and not has_function_privilege('public', 'atum.alias_directory_contacts(uuid,text[])', 'EXECUTE'),
  'the batch read is service-only');
select ok(not has_function_privilege('service_role', 'atum_private.alias_contacts_bound(uuid)', 'EXECUTE'),
  'the budget is private');
select ok(p.prosecdef and p.proconfig @> array['search_path=pg_catalog, pg_temp'], 'the definer search path is pinned')
  from pg_proc p where p.oid = 'atum.alias_directory_contacts(uuid,text[])'::regprocedure;

-- ── People: the caller, a teammate, a stranger in a shared room, a stranger, a suspended one ──
select set_config('t.me', atum.matrix_resolve_principal('https://contacts-0405.example', 'ME00000000000000000000000001')->>'principal', true);
select set_config('t.mate', atum.matrix_resolve_principal('https://contacts-0405.example', 'MATE0000000000000000000000001')->>'principal', true);
select set_config('t.roomie', atum.matrix_resolve_principal('https://contacts-0405.example', 'ROOMIE000000000000000000001')->>'principal', true);
select set_config('t.nobody', atum.matrix_resolve_principal('https://contacts-0405.example', 'NOBODY00000000000000000001')->>'principal', true);
select set_config('t.gone', atum.matrix_resolve_principal('https://contacts-0405.example', 'GONE000000000000000000000001')->>'principal', true);
select set_config('t.other', atum.matrix_resolve_principal('https://contacts-0405.example', 'OTHER00000000000000000000001')->>'principal', true);
select set_config('t.me_agent', atum.matrix_assign_agent(current_setting('t.me')::uuid, 'https://contacts-0405.example',
  'AGENTME00000000000000000001', '@agent-aaaaaaaaaaaaaaaaaaaa:people.example')::text, true);
select set_config('t.other_agent', atum.matrix_assign_agent(current_setting('t.other')::uuid, 'https://contacts-0405.example',
  'AGENTOTHER000000000000000001', '@agent-bbbbbbbbbbbbbbbbbbbb:people.example')::text, true);

select atum.matrix_human_user_record(current_setting('t.me')::uuid, 'https://contacts-0405.example', 'ME00000000000000000000000001', '@user-00000000000000000000000000000001:people.example');
select atum.matrix_human_user_record(current_setting('t.mate')::uuid, 'https://contacts-0405.example', 'MATE0000000000000000000000001', '@user-00000000000000000000000000000002:people.example');
select atum.matrix_human_user_record(current_setting('t.roomie')::uuid, 'https://contacts-0405.example', 'ROOMIE000000000000000000001', '@user-00000000000000000000000000000003:people.example');
select atum.matrix_human_user_record(current_setting('t.nobody')::uuid, 'https://contacts-0405.example', 'NOBODY00000000000000000001', '@user-00000000000000000000000000000004:people.example');
select atum.matrix_human_user_record(current_setting('t.gone')::uuid, 'https://contacts-0405.example', 'GONE000000000000000000000001', '@user-00000000000000000000000000000005:people.example');
select atum.matrix_human_user_record(current_setting('t.other')::uuid, 'https://contacts-0405.example', 'OTHER00000000000000000000001', '@user-00000000000000000000000000000006:people.example');

-- A company the caller and the teammate are active in; the stranger is only invited.
select set_config('t.company', atum.company_workspace_command(current_setting('t.me')::uuid, 'create', null,
  jsonb_build_object('requestId', gen_random_uuid(), 'displayName', 'Contacts 0405'))#>>'{company,id}', true);
insert into atum_private.company_memberships (company, member, role, state, invited_by, accepted_at)
  values (current_setting('t.company')::uuid, current_setting('t.mate')::uuid, 'member', 'active', current_setting('t.me')::uuid, clock_timestamp()),
         (current_setting('t.company')::uuid, current_setting('t.nobody')::uuid, 'member', 'invited', current_setting('t.me')::uuid, null);

-- Handles for everyone but one; operator-assigned as 0177's test does.
select atum.alias_operator_assign('op:contacts', 'mylan', current_setting('t.me')::uuid, 0, 'contacts test', false, '40500000-0000-4000-8000-000000000101');
select atum.alias_operator_assign('op:contacts', 'mate_lan', current_setting('t.mate')::uuid, 0, 'contacts test', false, '40500000-0000-4000-8000-000000000102');
select atum.alias_operator_assign('op:contacts', 'roomie', current_setting('t.roomie')::uuid, 0, 'contacts test', false, '40500000-0000-4000-8000-000000000103');
select atum.alias_operator_assign('op:contacts', 'nobody_lan', current_setting('t.nobody')::uuid, 0, 'contacts test', false, '40500000-0000-4000-8000-000000000104');
select atum.alias_operator_assign('op:contacts', 'gone_lan', current_setting('t.gone')::uuid, 0, 'contacts test', false, '40500000-0000-4000-8000-000000000105');
select atum.alias_operator_assign('op:contacts', 'mylan_helper_bot', current_setting('t.me_agent')::uuid, 0, 'contacts test', false, '40500000-0000-4000-8000-000000000106');
select atum.alias_operator_assign('op:contacts', 'other_helper_bot', current_setting('t.other_agent')::uuid, 0, 'contacts test', false, '40500000-0000-4000-8000-000000000107');
-- t.other holds no handle at all.

set local role service_role;
create temporary table ids on commit drop as
  select '@user-00000000000000000000000000000001:people.example'::text as me,
         '@user-00000000000000000000000000000002:people.example'::text as mate,
         '@user-00000000000000000000000000000003:people.example'::text as roomie,
         '@user-00000000000000000000000000000004:people.example'::text as nobody,
         '@user-00000000000000000000000000000005:people.example'::text as gone,
         '@user-00000000000000000000000000000006:people.example'::text as other,
         '@agent-aaaaaaaaaaaaaaaaaaaa:people.example'::text as my_agent,
         '@agent-bbbbbbbbbbbbbbbbbbbb:people.example'::text as other_agent,
         '@user-ffffffffffffffffffffffffffffffff:people.example'::text as unknown;

create temporary table answer on commit drop as
  select atum.alias_directory_contacts(current_setting('t.me')::uuid,
    array[(select me from ids), (select mate from ids), (select roomie from ids), (select nobody from ids),
      (select other from ids), (select my_agent from ids), (select other_agent from ids), (select unknown from ids)]) as j;

select is((select j->>'caller' from answer), (select me from ids), 'the caller''s own recorded Matrix ID is returned for the room check');
select is((select array_agg(e->>'matrixUser' order by o) from answer, jsonb_array_elements(j->'contacts') with ordinality as t(e, o)),
  array[(select me from ids), (select mate from ids), (select roomie from ids), (select nobody from ids), (select other from ids),
    (select my_agent from ids), (select other_agent from ids), (select unknown from ids)], 'one entry per ID, in request order');
select is((select array_agg(k order by k) from (select distinct jsonb_object_keys(e) k from answer, jsonb_array_elements(j->'contacts') e) x),
  array['generation', 'handle', 'linked', 'matrixUser'], 'each entry carries only the ID, the handle and the link');
select is((select e->>'handle' from answer, jsonb_array_elements(j->'contacts') e where e->>'matrixUser' = (select me from ids)), 'mylan',
  'the caller''s own handle resolves');
select is((select (e->>'linked')::boolean from answer, jsonb_array_elements(j->'contacts') e where e->>'matrixUser' = (select me from ids)), true,
  'and is linked');
select is((select e->>'handle' from answer, jsonb_array_elements(j->'contacts') e where e->>'matrixUser' = (select mate from ids)), 'mate_lan',
  'a company teammate''s handle resolves');
select is((select (e->>'linked')::boolean from answer, jsonb_array_elements(j->'contacts') e where e->>'matrixUser' = (select mate from ids)), true,
  'a teammate active in the caller''s company is linked');
select is((select e->>'handle' from answer, jsonb_array_elements(j->'contacts') e where e->>'matrixUser' = (select roomie from ids)), 'roomie',
  'a person outside every company still resolves to their handle for the Shell to confirm a room');
select is((select (e->>'linked')::boolean from answer, jsonb_array_elements(j->'contacts') e where e->>'matrixUser' = (select roomie from ids)), false,
  'but is not linked: the Shell must find a shared joined room');
select is((select (e->>'linked')::boolean from answer, jsonb_array_elements(j->'contacts') e where e->>'matrixUser' = (select nobody from ids)), false,
  'a person only invited to the caller''s company is not linked');
select is((select e->'handle' from answer, jsonb_array_elements(j->'contacts') e where e->>'matrixUser' = (select other from ids)), 'null'::jsonb,
  'a person with no handle answers null');
select is((select e->>'handle' from answer, jsonb_array_elements(j->'contacts') e where e->>'matrixUser' = (select my_agent from ids)), 'mylan_helper_bot',
  'the caller''s own assistant resolves');
select is((select (e->>'linked')::boolean from answer, jsonb_array_elements(j->'contacts') e where e->>'matrixUser' = (select my_agent from ids)), true,
  'and is linked through its owner');
select is((select (e->>'linked')::boolean from answer, jsonb_array_elements(j->'contacts') e where e->>'matrixUser' = (select other_agent from ids)), false,
  'another person''s assistant is not linked');
select is((select e from answer, jsonb_array_elements(j->'contacts') e where e->>'matrixUser' = (select unknown from ids)),
  jsonb_build_object('matrixUser', (select unknown from ids), 'handle', null, 'generation', null, 'linked', false),
  'an unrecorded ID is indistinguishable from a person with no handle');

-- A suspended person, a retired assistant and a held handle reveal nothing.
reset role;
update atum.principals set state = 'suspended' where id = current_setting('t.gone')::uuid;
set local role service_role;
select is((atum.alias_directory_contacts(current_setting('t.me')::uuid, array[(select gone from ids)]))->'contacts'->0,
  jsonb_build_object('matrixUser', (select gone from ids), 'handle', null, 'generation', null, 'linked', false),
  'a suspended person reveals no handle');
reset role;
update atum.principals set state = 'active' where id = current_setting('t.gone')::uuid;
update atum.principals set state = 'suspended' where id = current_setting('t.mate')::uuid;
set local role service_role;
select is((atum.alias_directory_contacts(current_setting('t.me')::uuid, array[(select mate from ids)]))->'contacts'->0->'handle', 'null'::jsonb,
  'a suspended teammate reveals no handle');
reset role;
update atum.principals set state = 'active' where id = current_setting('t.mate')::uuid;
update atum_private.company_memberships set state = 'removed' where company = current_setting('t.company')::uuid and member = current_setting('t.mate')::uuid;
set local role service_role;
select is((atum.alias_directory_contacts(current_setting('t.me')::uuid, array[(select mate from ids)]))->'contacts'->0->>'linked', 'false',
  'a removed teammate is no longer linked');

-- A person who is not a company member sees the same teammate as unlinked: the link is the caller's own.
select is((atum.alias_directory_contacts(current_setting('t.roomie')::uuid, array[(select me from ids), (select mate from ids)]))->'contacts'->0->>'linked',
  'false', 'the link is relative to the signed-in caller, not to the person asked about');

-- ── Input is closed ────────────────────────────────────────────────────────────────────
select throws_ok($$select atum.alias_directory_contacts(null, array['@a:b.c'])$$, '22023', 'alias_invalid', 'an owner is required');
select throws_ok($$select atum.alias_directory_contacts(current_setting('t.me')::uuid, null)$$, '22023', 'alias_invalid', 'a list is required');
select throws_ok($$select atum.alias_directory_contacts(current_setting('t.me')::uuid, array[]::text[])$$, '22023', 'alias_invalid', 'an empty list is refused');
select throws_ok(format($$select atum.alias_directory_contacts(%L::uuid, (select array_agg('@user-' || lpad(to_hex(n), 32, '0') || ':people.example') from generate_series(1, 51) n))$$,
  current_setting('t.me')), '22023', 'alias_invalid', 'more than 50 is refused');
select lives_ok(format($$select atum.alias_directory_contacts(%L::uuid, (select array_agg('@user-' || lpad(to_hex(n), 32, '0') || ':people.example') from generate_series(1, 50) n))$$,
  current_setting('t.me')), 'exactly 50 is accepted');
select throws_ok($$select atum.alias_directory_contacts(current_setting('t.me')::uuid, array['@a:b.c', '@a:b.c'])$$, '22023', 'alias_invalid', 'a duplicate is refused');
select throws_ok($$select atum.alias_directory_contacts(current_setting('t.me')::uuid, array['@A:b.c'])$$, '22023', 'alias_invalid', 'capitals in the local part are outside the grammar');
select throws_ok($$select atum.alias_directory_contacts(current_setting('t.me')::uuid, array['poon'])$$, '22023', 'alias_invalid', 'a handle is not a Matrix ID');
select throws_ok($$select atum.alias_directory_contacts(current_setting('t.me')::uuid, array[null]::text[])$$, '22023', 'alias_invalid', 'a null entry is refused');
select throws_ok($$select atum.alias_directory_contacts(current_setting('t.me')::uuid, array['@' || repeat('a', 250) || ':people.example'])$$, '22023', 'alias_invalid', 'an ID past Matrix''s 255-byte limit is refused');
select throws_ok($$select atum.alias_directory_contacts('40500000-0000-4000-8000-0000000000ff', array['@a:b.c'])$$, '42501', 'alias_denied', 'an unknown caller is refused');
reset role;
update atum.principals set state = 'suspended' where id = current_setting('t.me')::uuid;
set local role service_role;
select throws_ok($$select atum.alias_directory_contacts(current_setting('t.me')::uuid, array['@a:b.c'])$$, '42501', 'alias_denied', 'a suspended caller is refused');
reset role;
update atum.principals set state = 'active' where id = current_setting('t.me')::uuid;
set local role service_role;

-- ── The budget: 30 requests in ten minutes, answered PT429 with the wait ──────────────
create temporary table spent (n int) on commit drop;
grant all on spent to service_role;
do $$
declare i int;
begin
  for i in 1..30 loop
    perform atum.alias_directory_contacts(current_setting('t.other')::uuid, array['@a:b.c']);
  end loop;
  insert into spent values (30);
end $$;
select is((select n from spent), 30, 'thirty requests in ten minutes are answered');
select throws_ok($$select atum.alias_directory_contacts(current_setting('t.other')::uuid, array['@a:b.c'])$$, 'PT429', 'alias_rate_limited',
  'the thirty-first is refused');
select is((select e->>'handle' from jsonb_array_elements(atum.alias_directory_contacts(current_setting('t.nobody')::uuid, array[(select nobody from ids)])->'contacts') e),
  'nobody_lan', 'another owner''s budget is unaffected');
select is((select count(*)::int from pg_proc where pronamespace = 'atum'::regnamespace and proname = 'alias_directory_contacts'), 1,
  'there is one entry point');

select * from finish();
rollback;
